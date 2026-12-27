# Cascade for iOS

The Mac owns the session, its credentials for Claude and Codex, the worktree, terminal and transcript. A phone can leave and rejoin without starting another agent. The first release path uses Cascade Remote on a reachable network. No hosted Cascade service or VPN is required on a LAN.

## Implemented in this branch

1. In Cascade on the Mac, enable **Settings → Remote → Allow other Macs to connect** and click **Show Code**. The Mac shows a six-digit code for up to five minutes and accepts at most three attempts.
2. Choose a Bonjour result or enter the Mac's host and port on the phone. The phone uses the same SPAKE2 exchange and certificate pinning as another Mac. Discovery supplies an address only. The pairing result determines identity. When an active session list cannot reconnect, the client browses for the paired fingerprint and checks the announced address with a pinned, authenticated status read before updating Keychain.
3. Store the fingerprint, address, name and individual token in a device-only Keychain item. Pairing again replaces the previous token on first use. Forgetting on iOS clears the local entry. Remove the client on the Mac to revoke access and stop its streams.
4. In Tasks, subscribe to the selected Mac’s change stream and load its snapshots. While the sidebar is open, do this independently for each paired Mac. Pull to refresh is always available. Only the selected session loads a conversation. The chat view shared with the Mac (`crates/cascade-chat-view`) draws it. With VoiceOver on, or for a chat it cannot draw, a WKWebView renders the bundled ChatPage instead. Only the native client contacts the Mac. Neither screen asks GitHub to sync.
5. The phone attaches no terminal. A task’s run ID only says that it runs and which run a message is for. A question of the agent’s, a menu and a shell-only task are answered on the Mac.
6. Before Send, the phone finishes syncing the chat draft through `/api/session-input` and submits the exact text and run to `POST /api/session-input/send`. The Mac checks the shared draft and uses its chat delivery path even when the task is off screen. A successful send clears only the submitted version. Concurrent edits survive. The phone never retries a failed submission. Older hosts need an update for these actions.
   Files go first, in pieces of 192 KB, through `POST /api/session-input/file` (`{id, name, offset, size, data}`), and the message names their IDs. A piece may be sent again, and one out of order is refused. The Mac app keeps each file under its sender’s ID in the terminal’s own folder for pasted files, 25 MB at most, for a day (`RemoteFiles`), and pastes their paths one at a time, since Codex takes a picture only from a paste of its own. Return follows as it does for files sent from the Mac’s own chat.
   The Mac types it as its own chat does (`AppViewModel.sendRemoteChat`): at once, mid-turn too, after whatever is at the agent’s prompt, and a slash command during a turn goes to the CLI’s queue. Before pasting and before Return it checks the run, the foreground process group and the live grid, and only a question or a list there stops it (`RemoteAgentPrompt.asks`). The daemon reserves input through Return, releasing on completion, disconnect or expiry after five seconds. Acknowledgement means the PTY accepted the bytes. Check the conversation before retrying an ambiguous send.
7. Select a task under any Mac in the sidebar. Use **Settings → Devices** to pair or forget a Mac. Choose **Edit** to reorder Mac sections on this device without switching the active task. Each iPhone and iPad pairs separately even with a shared Apple Account. Within each section the sidebar follows the Mac’s grouping, filters and row order. The status ring uses the active agent’s color. Input takes priority over work. On first load, existing replies are the baseline unless the Mac reports `done`. The backend gives each completed turn an ID that survives hook replay. iOS keeps the latest completion ID and unread flag per Mac and conversation in UserDefaults. Older Macs use the activity timestamp as a fallback. A delayed first preview establishes a baseline, and older timestamps cannot replace newer receipts. A new completion lights the green dot even if the Mac has already read it. Clear it once the matching completed turn loads and its revision renders in the foreground. For tasks, the transcript must show a completed turn ending after the host’s turn start. For standalone chats, a late receipt can match a rendered turn by its ID. The chat view tells of each revision once it is drawn, and the page after React commits the snapshot. Forgetting a Mac clears its receipts. Pinching changes the saved chat text size and reflows the transcript within its viewport. It loads standalone chats using the paired listener’s read-only chat RPC. An unchanged standalone chat returns only its sequence and an unchanged flag on updated hosts. Keep drafts in memory per Mac and task, even when multiple Macs report the same task ID. Chat delivery stays with its draft when switching tasks.
8. Request chat writing tools, slash commands and file suggestions through `POST /api/session-input/compose`. The Mac resolves the live task, CLI and worktree and returns a draft edit or ranked suggestions with insertion text. The phone owns presentation and selection and ignores stale results. These requests never send a message. For session actions open the authenticated event stream before sending `/api/session-command` and match the completion by its receipt key. Never automatically repeat a write. Removal requires the host’s plan and the same session IDs at confirmation.
9. Tap the tabs button before **•••** for Chat and the task’s [open tabs](07-browser.md), listed as they are on the Mac. The Mac renders one viewport per task and sends HEVC over the paired TLS connection. On cellular, the client requests smaller frames at a lower rate. The host skips identical video frames and compresses large JSON responses with gzip.
10. Choose **Continue in Claude** or **Continue in Codex** in the task actions or the sidebar context menu. Confirming sends `handoff` with the session ID, recorded source agent and destination agent. For a running agent the host requires a confirmed idle state, an empty idle prompt, no outstanding question and a foreground process group matching the one recorded at launch. It waits for the replacement shell and checks that the launched agent holds the foreground before reporting success. If the agent fails to start, the peer gets a warning. An untouched replacement shell back at its prompt is retired so the task can be started again on the Mac or from a paired Mac; the iPhone cannot start one. A failed switch on a stopped task leaves it stopped. The Mac keeps its current selection. A changed agent replaces the mobile transcript while preserving the draft.

The Mac's existing paired-client authorization applies, including capabilities available to another Mac even where the iOS UI has no corresponding action. Pair only trusted devices. The phone does not receive the Mac's CLI sign-in files through the pairing exchange. A message to an agent acts with the privileges that agent has there, and the Mac still serves `/api/terminal` to a paired Mac.

## Refresh and connection lifetime

The mobile transport shares one Tokio runtime. A short cache (`pool.rs`, shared with the Mac; see [One pipeline](05-mac-to-mac.md)) reuses authenticated HTTP/1 connections to the same address and certificate fingerprint. Each request still presents its own token. Only GETs and the two read-only chat RPCs can retry on a stale connection. Pairing, commands, and streams use dedicated connections.

`GET /api/stream?changes=true` subscribes before the first snapshot. Updated hosts send change types and thread IDs without conversation bodies. Older hosts can send the ordinary event payload, which the mobile transport reduces to the same signals. Status changes fetch the session report without reloading the project or task lists. A chat thread event wakes only its selected conversation. The client coalesces bursts and requests a fresh list on reconnect, on a missed batch and every minute. A stream silent for 45 seconds is disconnected. Without a stream the client refreshes lists and retries every ten seconds, or twenty seconds if the Mac is unreachable.

The last task list and the last 20 conversations of each Mac are kept on the phone (`KeptAnswers`), unreadable while it is locked and removed when the Mac is forgotten. They are shown at once, before the Mac answers, and nothing in them is shown as running.

`GET /api/session-status?sidebar=true` returns session states and the ordered folder and row IDs from the Mac’s unfolded sidebar. Reordering alone triggers a status event. Each device can collapse folders independently. A missing or null layout falls back to the received lists in their original order within each folder. An empty layout means the Mac has no visible rows. Clients that omit the query still receive the session states alone.

Only the visible conversation reads its revision. An unchanged revision keeps the existing snapshot. Reading, its pace and following events are the same code as between two Macs ([One pipeline](05-mac-to-mac.md)). An agent transcript is read again as soon as the last read is answered, half a second apart at least: the Mac holds each read until there is something new. A chat is read again when an event names it, every minute with a healthy stream and every two seconds without one. The shared draft is compared every half second while either side types, and every two seconds after ten quiet ones. A failed detail read backs off to ten seconds. A phone reads a session's transcript in parts: `GET /api/session-transcript` takes `last`, how many of the person's messages with what came of them, and `from`, the turn its part starts at, and answers with its own `from` and whether there is anything `earlier`. A poll names the turn and `last=0`, so the part stays the same one as the chat grows. The Mac reads only the last 4 MB of the transcript until a phone asks for what is before that; then it reads the whole file once, and on from there. An older Mac ignores both and sends all of it.

## Next transport, in order

### 1. Connecting from another network

Built, for one's own devices and for people invited: [08-anywhere.md](08-anywhere.md). iCloud introduces the two devices and they connect directly over QUIC, rather than the WebRTC first planned here, so the listener's routes, token check and streams run over it unchanged.

Still to do: limit what an invited device may do, which now is what any paired one may.

### 2. Media over the direct connection

The channels below were planned over WebRTC. Requests, events and terminals now each use a QUIC stream. The video rows remain a plan.

| Surface | Planned WebRTC transport | Recovery |
|---|---|---|
| Control | Reliable ordered DataChannel with protocol version, device grant and per-request ID | Renegotiate capabilities after reconnect |
| Terminal | Separate ordered reliable DataChannel per attachment, sequenced PTY bytes and explicit keystrokes | Fresh snapshot or replay cursor, never repeat input |
| WebChat | Reliable ordered DataChannel with thread snapshots, structured deltas, approvals and request acknowledgements | Reconcile by thread revision and command ID |
| Simulator and browser preview | Separate low-latency video tracks with H.264 where negotiated | Request a keyframe on resume or loss |
| Interactive preview | Ordered reliable taps and key events, coalesced pointer motion | Reject input for stale viewport generations |

Apply the existing listener's route and operation checks to every transport. Keep the loopback backend, frame socket credentials and daemon socket private. Close viewers in the background. Avoid unbounded frame queues or any remote backpressure on local terminal output.

### 3. WebChat and visual surfaces

The current Chat screen displays CLI transcripts and sends to the running agent. Standalone Synara chat threads have their own RPC model. Add a host-side allowlist for thread subscription, send, cancel and approval replies, with tests for stale grants and repeated requests. Keep CLI-specific behavior in the Mac adapters. This does not require an ACP migration or another view of the conversation.

For Simulator, consume Cascade's device stream on the host, packetize the video and return input through the device manager. For browser video over WebRTC, retain the existing paired-device permissions and tab handoff. Stop capture on dismissal or revocation. Validate orientation, scaling and viewport generation before accepting input. Do not send DOM contents, cookies or host socket tokens to a remote page.

## Acceptance checks for later phases

- Same-account and invited devices pair separately. Revoking one cuts its existing sessions without affecting the other.
- A phone going to sleep, switching networks or receiving a delayed offer never resubmits a command.
- A failed ICE attempt has a bounded timeout and a useful error. A slow viewer cannot stall Ghostty.
- Reconnecting while a CLI asks for approval cannot turn a previous reply into an answer for the new prompt.
