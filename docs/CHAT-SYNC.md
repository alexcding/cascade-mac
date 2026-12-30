# One chat, many screens

How a chat shows the same thing on this Mac, an iPhone and another Mac, and the same as the CLI in its terminal.

Status: this Mac's own chat of a session is on it (steps 1 to 4). So are a paired Mac's session here and an iPhone (step 5's conversation), which ask a Mac whose Cascade is older the old way. What is not marked as built is **design**. The syncing is done by Loro ("The library").

## The rule

- **The Mac that runs the agent owns the session's state.** There is one copy of it, in that Mac's backend.
- **Each client has one reader.** It follows that state and draws it. It works nothing out for itself, so no two can disagree.
- **This Mac's own chat is a client like the others.** Only the transport differs: a call inside the app, or the network.
- **Only the latest page is kept in sync.** What is before it is streamed from the file a page at a time, when someone scrolls to it, and is kept
  by nobody but the client that shows it.
- **A page has a fixed size**, however long the session or one turn of it is. Older pages scrolled to are held in the client's memory alone, and
  a new message takes it back to the latest page.
- **Clients never change what they show by themselves.** They send a command, the owner does it once, and every client is told.

## Two parts, one between them

```
Claude / Codex  <-->  CLI adapter  <-->  the session's state  <-->  client sync  <-->  Mac chat, iPhone, other Macs
```

- **The CLI adapter keeps the CLI and the state in step, and does nothing else.** It reads the transcript, the hooks and the terminal's screen into the state,
  and carries a command out in the CLI: types a message, answers a prompt, stops a turn. All that differs between Claude and Codex is here. It knows of no client.
- **The client sync keeps the state and every client in step.** Pages, revisions, the held request and the network are here. It knows of no CLI.

A new CLI is a new adapter, and every client has it. A new kind of client changes no adapter.

Who does what, as built:

| Part | Where | Does | Never |
|---|---|---|---|
| CLI adapter | `AgentDriver` in the app, `AgentProbe` in the backend, one of each for a CLI | reads its messages, its text field (`promptField`) and what it asks on its screen (`screenPrompt`); knows its keys | knows a client |
| Text field | `PromptMirror`, one for each terminal | keeps the CLI's text field and the draft the same | knows a CLI |
| What it asks | `agents/permission.rs`, one list, filled by hooks and by `ScreenAsks` | holds each prompt until its first answer, and tells every screen when it goes | decides one itself |
| Session's state | `cascade-sync`, `remote/sync.rs` on the owning Mac | the one truth: saves and streams it | knows a CLI's screen |
| Chat screens | the Mac's chat, a paired Mac's, an iPhone's | show the state and send commands | touch a CLI |

## Today

An open session on the iPhone is four reads, each with its own idea of what is new: the conversation (`session-transcript`), how the
agent is (`session-status`, `session-agent`), what it asks (within the transcript there, `session-asks` on a Mac) and the draft
(`session-input`). The Mac's chat has another way for each. They were added one at a time, and each pair can be out of step.

## The state

| Part | From | Shared by all |
|---|---|---|
| Conversation | the CLI's transcript file, followed by one reader | yes |
| Agent | hooks and the transcript: working, at its prompt, stopped; its model and context | yes |
| Asks | the permission bridge, and lists read from the terminal's screen | yes |
| Draft | what is typed in any chat box, or in the CLI's own text field | yes |
| Sent | messages typed into the CLI that its transcript does not have yet | yes |
| Place | how far up a client scrolled and how much it loaded | **no, each client's own** |

**It is one entity for each session**, kept as one table, written by the adapter and read by the client sync: a row for each thing a client draws, the latest items of the conversation and every part
above that is shared. Each change takes the next number, one count for them all. A client says the last number it has and is given the rows changed since, so
there is one thing to sync, whatever is added to the state later.

The table is a cache in `data.db`. It holds the latest page of a conversation and never its history, which is read from the CLI's file. Whatever the CLI's
file, hooks or screen say again is right over what the table says: after a restart the adapter goes over it, and thrown away it is made again. The draft alone has
no other original, and is kept where it is kept today.

Rows that leave the latest page are not told one by one. Each answer says where the page starts now, and what is before that is let go. A row that changed
ten times since a client last asked is sent once, as it is now. So an agent that writes fast costs a slow client no more than the page.

Clients are sent rows, never the database or its file: another version of the app has another table, and a phone wants one session of it.

## Following

One held request: "I have the state up to here (`revision`)". It is
answered once any part is new, with the rows that changed and one new revision, the table's number, for them all. So an approval and the message that
led to it come together when both are small. A client that was away asks with its old revision and is told how things are now, once: nothing is queued for it.

Opening is the same request with no revision, and answers the latest page.

## Files

The Mac a session runs on is the source of truth. Every screen is a read-only copy of it, that Mac's own chat too: what a person does there is a command, a new draft among them.

- **The owner's file**, `<data>/chats/<session>.loro`, has the first level: the state, the latest page, the draft. It is written before a change is told and goes with the session. When the app starts again, a screen that has all of
  it is sent nothing.
- **A paired screen's file** (`Client::save`) has the messages and the draft, to show at once and with no connection. It has no state: a prompt out of a file may be answered long since. A Mac has one for each session of a paired Mac it showed,
  `<data>/chats/peers/<mac>/<session>.loro` (`sync.rs` `peer_session_chat`), gone with the session there or the pairing. An iPhone keeps the page it showed as before (`KeptAnswers`), and its copy in memory alone.
  This Mac's own chat has none and needs none: it is answered here, in 11 to 19 ms for sessions of 146 to 255 MB, sooner than anything could be shown before it.
- **An owner whose file is older than what a screen has** (the Mac lost its power) finds changes it never wrote there, and sends that screen the whole under a new name.
- What was opened in a step is a screen's own, for as long as it is open: it is in no file and in no other screen.

## Steps

What is folded behind a `>` in the chat is not synced. Measured on the latest pages of six real sessions, 91% of them was what tools were given and gave back.

- **Synced: one row for each tool call**, `tool:{call}`, which changes in place as it ends: the tool, the line it is about, its status, the lines each edit added and took out, and the first 400 characters of why it
  failed (`chat/steps.rs`). Thinking is sent whole: it is about 1%.
- **Opened by a person: `GET /api/session-step`** answers that one call whole, to the screen that asked. It is found by its own id, from the file's end back (`agents/transcript/page.rs` `step`), so it opens wherever its row is by now. It is read from the CLI's file, is no part of the synced document, and is written nowhere. The screen keeps it in memory
  until the step is closed or the chat is left, and asks again when a running one ends.
- **On screen now**, before the switch to the synced document: a session's chat on the Mac, on the iPhone and of a paired Mac reads its thread with `brief=true`, which has
  these rows, and `ChatSteps` (`macos/Services/Chat/ChatRowsBridge.swift`, both apps') asks for a step as the chat view wants it (`Output::wants`). Its row says "Loading…" once that has taken 0.2 seconds, and
  offers another try when it fails. An older Mac knows of no `brief` and sends its steps whole, which open as they did; so do our own chats' (`LiveChat`).
- What is open is each screen's own.

## Pages

As chat apps do it: the newest messages are live, history comes a page at a time by a cursor, and every item has an ID that never changes.

- **An item** is a message, a stretch of thinking, a tool call or its result. Its ID is made from its own line in the file, never from its number in a
  turn, which would change with where a page starts. It names the turn it is of, so a page may start in the middle of one: a turn can be longer than any page.
- **A page is 50 items or 1 MB of the file, whichever comes first.** What a tool printed is cut short as now, and a single line longer than a page is
  a page by itself.
- **The latest page** is the one in sync. As the agent writes, its start moves on, so it stays within its size.
- **Built**: `GET /api/session-page` gives one older page, and `cascade_sync::Client` joins it (`history.rs`): `read_back` as the reader leaves the end, `older` for what to ask, `take_page` for the answer, `show_latest` back at the end. A row that left the latest page while its step ran is not told how that ended until it is opened or the reader is back at the end.
- **An older page** is asked for with the cursor of the oldest item the client has (`before`). It is sent once and by itself, not with all that comes after it, and the
  backend forgets it. The same cursor gives every client the same page.
- **The client joins them by ID**: one it has is replaced. A call comes with its result, though that is written past the page's end, so there is nothing else to join. This is one piece of code, in the chat view
  both apps share.
- **Scrolling back grows what the client holds**, in memory alone. **New messages bring it back to the latest page**, and the older ones are let go.
  Someone reading further up is not moved: they are told there is something new, and the older pages go once they are back at the end, or send a message.

A client that was away for longer than the latest page reaches back does not fetch what is between: it opens at the latest page, and what it missed is history like any other. A screen that still shows what was before (`Screen`, a chat this app keeps) does: the pages between are read until they come to it, so nothing goes from over the reader (`Client::apart`); past 40 pages, or in another conversation, it is let go.

So the backend holds one page for each session someone looks at, whether the file has 1 MB or 1 GB, and a client one, more only while someone reads back. A cursor is a place in one file: after
`/clear`, or in a file written anew, it is refused and the client opens again.

Older iPhones and Macs ask for everything from a message to the end. They are answered as today until they are no longer supported, by the code of today.

## The format

**One entity for each session**, `ChatSession`: what it is synced by, how it is now, and its log. JSON on the wire, the same type in the backend and both apps.

```json
{
  "v": 1,
  "session": "4F1C",
  "sync": { "table": "9f2c", "state": 815, "log": 813, "more": false, "check": "5be1c0d2" },
  "state": {
    "agent": { "seq": 815, "cli": "claude", "status": "asking", "model": "opus", "context": 0.42 },
    "asks": { "seq": 814, "list": [ { "id": "p7", "type": "approval", "tool": "Bash", "detail": "git push", "choices": ["allow", "deny"] } ] },
    "draft": { "seq": 790, "text": "and then run the te" },
    "sent": { "seq": 801, "list": [] }
  },
  "log": {
    "start": 48211904,
    "earlier": "77120:48211904",
    "items": [
      { "id": "a91:0", "seq": 812, "at": 48290113, "time": "2026-12-29T14:03:11.204Z", "turn": "u77", "kind": "text", "role": "assistant", "text": "Pushing now." },
      { "id": "a91:1", "seq": 813, "at": 48290113, "time": "2026-12-29T14:03:11.204Z", "turn": "u77", "kind": "tool", "name": "Bash", "input": { "command": "git push" }, "status": "running" }
    ]
  }
}
```

**A change is the same entity with only what changed in it.** This one is a dismissed prompt:

```json
{
  "v": 1,
  "session": "4F1C",
  "sync": { "table": "9f2c", "state": 817, "log": 813, "more": false, "check": "c03a77e1" },
  "state": {
    "agent": { "seq": 817, "cli": "claude", "status": "working", "model": "opus", "context": 0.42 },
    "asks": { "seq": 816, "list": [] }
  }
}
```

**A page of history** is the same entity with a log alone, whose items have no `seq`, as they do not change:

```json
{
  "v": 1,
  "session": "4F1C",
  "log": {
    "earlier": "77120:47163328",
    "items": [ { "id": "u76:0", "at": 47201377, "time": "2026-12-29T13:58:40.017Z", "turn": "u76", "kind": "text", "role": "user", "text": "Fix the sidebar" } ]
  }
}
```

A command, from any client:

```json
{ "v": 1, "session": "4F1C", "id": "c-20f1", "do": "answer", "data": { "ask": "p7", "choice": "allow" } }
```

Each part of `state` and each item of the log is a **row** of the table, and is sent whole or not at all.

- **The state** has `agent`, `asks`, `draft` and `sent`. A list is sent whole. A prompt that is answered or dismissed is an `asks` without it, so nothing
  is ever deleted by name.
- **The log's items** are `text`, `thinking` and `tool`. `id` is the item's from its line, `at` its line's place in the file, which they are ordered by (then by `id`'s number),
  and `turn` the message it answers. A tool's result is the same item again, with its `status` and `output`.
- `sync.state` and `sync.log` are the last change the client now has of each, and what it asks with next. `table` names the owner's table: another one than the client's, and it
  empties its own first. `more` says that the log goes on in the next answer.
- `start` is where the latest page begins: conversation rows before it are let go. `earlier` is the cursor of the page before, or null at the beginning.
- `check` is a hash of the name or `id`, and the `seq`, of every row the client should have now. When its own differ, it empties its table and asks again from nothing. A mistake in
  the sync then mends itself with the next change, and is logged.
- **The draft is one value**, as every other part of the state: the last change to reach the owner wins, on every screen (decided 2026-12-29). Two people typing at the same moment lose one's letters.
  What was typed with no connection goes over the owner's draft at the next one; with nothing typed meanwhile, the owner's is taken. Sent, it is empty everywhere.
  Where a reader is, the cursor and the steps opened are each screen's own.
- `do` is `send`, `answer`, `dismiss`, `stop` or `draft`. The command's `id` makes one sent twice happen once.
- **A part, a `kind` or a field a client does not know is left alone**, so an older app goes on working when something is added. `v` changes only when that is not enough.

## The library

The syncing is **Loro**'s (loro.dev, MIT, a Rust crate), not ours. A session is two Loro documents: the state, a map with the draft in it, and the log, a list of maps. The JSON above is what is in the document;
what goes over the network is Loro's own binary. Both apps already have Rust in them (the backend, `ios/Transport`), so its Swift package is not needed.

| Made by hand above | Loro's |
|---|---|
| change numbers, `sync.state`, `sync.log` | its version (`oplog_vv`): a client sends the one it has |
| the rows changed since | `export(updates(from))`, and `import` on the other side |
| merging into the client's copy, `check` | `import`, which takes a change once, in any order |
| a client that starts from nothing | `export(shallow_snapshot)`: the document as it is, without its past |
| telling the views | `subscribe` |

**Ours is what no library has:** the adapters, history read from the CLI's file, the connection, and the rule that the owner decides. A document like this takes the last write, where a prompt must take the first
answer. So a client writes nothing in it: all it does is a command, and the owner writes what came of it.

The document's past is dropped but for the last 250 to 500 changes, or it grows for as long as the agent works. A client from before that is given the document whole.

Tried with 2,000 changes of a real session, one owner and one follower in one process, the last 50 items kept, release build:

| | One update | Make and apply it, median (99 of 100) | A new client gets | The owner holds |
|---|---|---|---|---|
| Loro, past dropped | 394 bytes | 0.011 ms (0.020) | 43 KB | 1.4 MB |
| Yjs (`yrs`) | 702 bytes | 0.029 ms (0.065) | 126 KB | 1.0 MB |
| Automerge | 414 bytes | 0.163 ms (0.340) | 689 KB | 4.2 MB |
| JSON by hand | 487 bytes | 0.003 ms (0.018) | 81 KB | 0.2 MB |

Tried as well:

- **It adds about 3 MB to each app** (a small program with it and without it, built for size; more when built for speed).
- **A follower that was away**: 100 changes behind it is sent 42 KB, 2,000 behind 649 KB, while the whole document is 20 KB. So the owner sends the whole whenever that is less.
- **A follower from before the past was dropped is not told so.** `import` answers that all is well and leaves the changes `pending`, and the follower stays as it was. The owner must compare the
  version it is sent with `shallow_since_vv` and send the whole, and a follower that finds anything `pending` opens anew. This needs a test of its own.

- **A bad network, with a whole session of 104 MB in the document**: 1,000 new lines, of which 91 were lost, 107 came twice and 106 late. Loro, Yjs and Automerge each said that something was missing, and each was the
  same as the owner after one exchange (1.7 MB, 0.5 to 14 ms). After a loss nothing newer shows until that exchange, so it is made at once. The owner ended and started again: the same.
- **1,000 damaged updates**: Loro refused 956 and 44 did no harm. Automerge left all of them out and said nothing. Yjs took 275 and had wrong text. Our connection is encrypted and drops what is damaged before that.
- **1 Mbps, 50 ms each way**: the latest page opens in 0.23 s with Loro, a new line shows after 65 ms.

Two documents for each session, the state and the log, as one update could not put its state before its log. An answer has what is new of both. It is Loro's binary, so the JSON above is what a screen reads out of its copy. For now the log's items are the chat thread's own messages and
activities, which both apps draw already.

Loro itself loses two things: the order of an object's fields, and whole numbers past `i64`. So a value with fields or items is kept as its JSON text, exactly as it was, and only the entity's own fields are Loro's.

One line of a conversation is about 0.9 KB through the whole of it, the thread's times and turn with it (200 lines, a test's).

## Voice

- **Sound is never in the document.** It is many small pieces a second, each worth nothing a moment later, and a document keeps and repeats all it is given. It has a line of its own, as
  dictation has now (`DictationFrame`: AAC in numbered packets).
- **Whether someone speaks is found where the microphone is**, never at the other end of a network.
- **What came of it is state**: `voice`, with which device listens, and whether it is idle, listening, hearing speech or writing it down. All clients show it.
- **The words go in the draft**, which every client has already.
- **The level of the microphone**, for a moving waveform, changes too often to be kept: Loro's `EphemeralStore` sends such things without keeping them.

## Order and what goes first

**Order is by number, never by time.** Two devices' clocks differ, and a clock can be set back. The owner numbers each change as it makes it, and that is the order. `time` is the
CLI's own, for showing "14:03" and nothing else.

**What a person waits for goes first**, in this order:

1. Commands: allow, stop, send.
2. `state`: a prompt, that the agent stopped, the draft.
3. The log's new items.
4. Pages of history.

So the state and the log each have a number. An answer has all the state that changed, then as much of the log as fits in 64 KB (one item at least), and says `more` when there is more. A prompt is never
behind a long tool output: the state goes with the next answer, however much of the log is still to come. One item larger than that is sent with its text cut, `cut: true`, and read whole as a page when it
is opened. `check` is compared once `more` is false.

**JSON is how it is written down, and can change without the rest.** An answer is a few hundred bytes to 64 KB, where reading JSON takes far less than the network. Should a measurement on a phone say otherwise,
the same entity goes as MessagePack or CBOR, named in the request. Sound, pictures and the simulator's video are not in it: they have a line of their own (`remote/live.rs`), in binary.

## The protocol

Three requests, from a client to the owner. The owner never calls a client: an update is the answer to a request that waits.

| Request | Client sends | Owner answers |
|---|---|---|
| **follow** | `{ "v": 1, "session": "4F1C", "table": "9f2c", "state": 811, "log": 811, "wait": 8 }` | the rows after those, at once if there are any, else as soon as there are, else after `wait` seconds an answer with none |
| **page** | `{ "v": 1, "session": "4F1C", "before": "77120:48211904" }` | that page of history |
| **command** | `{ "v": 1, "session": "4F1C", "id": "c-20f1", "do": "answer", "data": {} }` | `{ "id": "c-20f1", "ok": true, "seq": 816 }`, or why not |

**In turn:**

1. The client opens with `follow` and no `table` or numbers. It gets the latest page and all the state.
2. It asks again at once with the numbers it was given, and so on for as long as the chat is on screen. One `follow` at a time for a session.
3. Pages and commands go beside it, and never wait for it.
4. A command's answer says the `seq` its change has. The client takes "sending" off once it has that one, by `follow`.
5. Off screen, it stops asking. There is nothing to close: the owner keeps nothing of a client.

**When it cannot be done**, the answer is `{ "error": "…" }`:

| `error` | Means | The client |
|---|---|---|
| `reset` | the table is another, or the number is unknown | empties its copy and opens |
| `gone` | no such session, page or prompt any more | drops it; a prompt was answered elsewhere |
| `refused` | not allowed from there, with `why` | takes "sending" off and shows `why` |
| `version` | `v` is older than the owner speaks | says to update the app |

No answer at all is the network: it asks again after 1 second, then 2, 4, up to 30, and at once when the network is back or the app comes to the front.

**What carries it.** The same three requests either way: a call inside the app for the Mac's own chat, and for a paired device the connection there is (QUIC, or TCP), with its encryption, token
and gzip. Commands go before `follow`, and `follow` before pages (`quic::urgency`).

An owner too old for this has no such request. The client then uses the ones of today.

## Each client's copy

A client keeps the same table, for the sessions it shows, and its views observe that and nothing else:

```
owner's table  --changed rows-->  client's table  --observed-->  views
      ^                                                            |
      +------------------------- command --------------------------+
```

- **Rows come in one transaction with their number**, so a view never sees half of an answer, and a client that is ended goes on from the number it has.
- **A client never writes a shared row itself.** What the person does goes to the owner as a command, and comes back as a changed row, to that client as to all.
  Until then the client marks it as on its way (a message being sent, a prompt being answered), and takes the mark off if the owner refuses.
- **It is a copy.** When it does not fit the owner's, another version of the table or a number the owner does not know, it is emptied and filled from the latest page.
- This Mac's chat observes the owner's table itself, through the same interface: there is no second copy on one Mac.

## Commands

Send, answer, dismiss, stop, and edit the draft. Each has an ID, so one asked for again on a bad network is done once.

**A message sent in any chat is typed into the CLI, and the owner types it** (`AppViewModel.sendRemoteChat`), for an iPhone and a paired Mac alike (`/api/session-input/send`). It alone knows what is at the
prompt: the CLI's grey suggestion reads as a draft in the terminal's rows, and only the cursor there tells the two apart. So no client reads another Mac's rows to decide whether a message may go. With the
message goes what the sender knew the draft to be, and the owner empties its own draft of that alone. A Mac from before this is typed into from here, as before.

**The first answer wins.** A prompt shows on every client. Answered or dismissed on one, it leaves the others with the next answer to
their held request, and a late answer is told it no longer waits. Answered in the terminal, the same. Dismissed means left to the terminal, where the
CLI still asks.

**A prompt comes from a hook, or from the screen, into one list.** With hooks installed the CLI tells of it (`agents::permission::request`). Where none does, not installed or not trusted yet, `ScreenAsks` looks at the
terminal once its output comes to rest, and the CLI's adapter reads the permission there (`AgentDriver.screenPrompt`): only one shown whole, its heading, its command and its choices in sight. A long one that scrolls or is cut short stays the terminal's, and so does Codex's for a file edit, which does not say what it would write. It is offered through
`/api/agent/permission/screen` to the same list, so every screen shows and answers it with what it has already. A yes for this once and a no are all it offers; the CLI's lasting choices stay in the terminal. The answer
comes back to the app, which looks again: the same prompt still up, its marker seen on the yes, and only then Return, to the agent and never to a shell. A no is Escape. Answered in the terminal, it goes from every
screen; a hook that tells of the same prompt takes its place.

## The CLI and the chat

The same as the terminal, as far as the CLI tells of it. What it does not:

- Text as it is being written: the transcript has a message once it is whole.
- A list or a question no hook tells of. Codex's lists are read from the screen; Claude's are not, and show as a note. A permission is read from both.

**What is typed in the CLI's text field is the draft too**, both ways (`PromptMirror`): written in the terminal it is in every chat box, and written in a box it is in the CLI's field. The later change wins. It is typed
only at the agent's own empty or agreed prompt, never at a question or a shell. A draft the CLI would act on as it is typed is left out of the terminal: one starting with `/`, `!` or `?`, ending in `@…`, over ten
lines or a thousand characters. A message being sent holds it, so a draft never goes in front of a message.

## The client

One `ChatClient` for both apps, in the sources they already share (`macos/Services/Chat`): the one reader, the state as it was last told, the
commands, and the client's own place. It takes a transport: the backend in the app, or a paired Mac. The views draw it.
`TranscriptChatModel`, the paired session's wiring and `ConversationView`'s reads become this.

Chats Cascade runs itself (`LiveChat`) have an engine that tells of each change. They come to the same client last, with the engine in place of the reader.

## Out of step

A client is behind for as long as a message takes, or for as long as it is away. It must never stay wrong:

| What | What is done |
|---|---|
| An answer is lost | The client's number has not moved: it asks again with the same one |
| An answer comes twice, or an older one late | Rows with a `seq` the client already has are left out |
| The client was away, or ended | It asks with the number it has, and gets how things are now |
| The owner restarts, or its table is made anew | `table` is another: the client starts from nothing |
| Two clients answer one prompt | The owner takes the first, and both see that one |
| A command got no answer | It is sent again with its `id`, and done once |
| A mistake in the code | `check` differs: the client starts from nothing |

**Between the CLI and the owner** it is weaker, since the CLI promises nothing. Messages are its own file's. That it works, waits or asks is told by hooks, and one can be missing:
the transcript and the terminal's screen are looked at as well, and the state is worked out again from them rather than added to.

## In what order

Each step ships by itself. The routes of today stay for older iPhones and Macs.

1. **The transcript's reader** (`agents/transcript/follow.rs`). Built. A line is parsed once, however many screens show it.
2. **Pages of a fixed size**: IDs from the line and the backend's read of a page (`agents/transcript/page.rs`, `before` in the transcript's request), built. Left: the latest page kept to its size, and the chat view joining one above, and letting them go at the end, without moving what is read.
   What was said before the end is then kept for older clients alone (`Earlier`).
3. **The state and its one request**, in the backend, beside the routes there are. Built: `crates/cascade-sync` has the owner's side and a client's, over Loro, and `POST /api/session-sync`
   (`remote/sync.rs`) serves a session on this Mac and to a paired device. The draft is in the state. Left: `sent`.
4. **This Mac's chat.** Built for the conversation: `cascade_sync::Screen` is a screen's copy read as the thread the chat view draws, and `GET /api/session-chat` (`remote/sync.rs`) has one for each
   chat this app keeps. Each poll reads it; older pages come with `older=true`, back to a message of the person's. Nothing goes from over a reader while that copy is kept.
   The same answer tells how the agent is (`agent`: back at its prompt, asking there, what its CLI can do), so the chat has one reader. What the person said long before, for Up in the box, is read once as the chat is shown.
5. **The iPhone and a paired Mac's session** on it. Built: the conversation, how the agent is and what it asks come in one answer.
6. **Cascade's own chats** on it.

## How it is proved

- Two clients and a terminal on one session, in a test: each command from each, and every client ends with the same state.
- A prompt answered and dismissed from each client and in the terminal, two at once included.
- Answers dropped, doubled and out of order at random, for thousands of changes: every client ends with the owner's rows, and `check` never had to mend one.
- A client away and back; a command sent twice; the file cut short, replaced, or cut inside a line.
- The 1.1 GB session scrolled from its end to its start and back: every message is met once and in order, the backend never holds more than a page, and the client is back to one after the next message.
- `remote/bench.rs` before and after: no reply slower.
- By hand: this Mac, an iPhone and a second Mac on one session.

Step 1 was held against the code before it: 15 real transcripts, Claude's and Codex's, written in random pieces, answered the same after each. For a line
added, 0.05 to 0.2 ms in place of 4 to 15.
