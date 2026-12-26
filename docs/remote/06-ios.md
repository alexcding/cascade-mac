# Cascade for iOS

The Mac owns the session, its credentials for Claude and Codex, the worktree, terminal and transcript. A phone can leave and rejoin without starting another agent. The first release path uses Cascade Remote on a reachable network. No hosted Cascade service or VPN is required on a LAN.

## Implemented in this branch

1. In Cascade on the Mac, enable **Settings → Remote → Allow other Macs to connect** and click **Show Code**. The Mac shows a six-digit code for up to five minutes and accepts at most three attempts.
2. Choose a Bonjour result or enter the Mac's host and port on the phone. The phone uses the same SPAKE2 exchange and certificate pinning as another Mac. Discovery supplies an address only. The pairing result determines identity. When an active session list cannot reconnect, the client browses for the paired fingerprint and checks the announced address with a pinned, authenticated status read before updating Keychain.
3. Store the fingerprint, address, name and individual token in a device-only Keychain item. Pairing again replaces the previous token on first use. Forgetting on iOS clears the local entry. Remove the client on the Mac to revoke access and stop its streams.
4. In Tasks, subscribe to the selected Mac’s change stream and load its snapshots. While the sidebar is open, do this independently for each paired Mac. Pull to refresh is always available. Only the selected session loads a conversation or attaches a terminal. A WKWebView renders the same bundled ChatPage as macOS. Only the native client contacts the Mac. Neither screen asks GitHub to sync.
5. For a live session, upgrade the pinned connection at `/api/terminal` to `cascade-pty`. Match both the session key and the run ID on the same connection before attaching. Replay the available ring, skip already replayed sequence numbers and stop on a gap. Input is never replayed after reconnect.
6. Before Send, the phone finishes syncing the chat draft through `/api/session-input` and submits the exact text and run to `POST /api/session-input/send`. The Mac checks the shared draft and uses its chat delivery path even when the task is off screen. A successful send clears only the submitted version. Concurrent edits survive. The phone never retries a failed submission or sends Chat through Terminal. Older hosts need an update for these actions.
   The Mac checks the live grid, outstanding questions, run, turn and foreground process group before pasting and before Return. It preserves existing CLI input, rejects slash commands during a busy turn and verifies the pasted text before pressing Return. The daemon reserves input through Return, releasing on completion, disconnect or expiry after five seconds. Acknowledgement means the PTY accepted the bytes. Check Terminal before retrying an ambiguous send.
7. Use **••• → Terminal** for direct keys and interactive prompts. Standalone keys go through immediately. A line uses the terminal’s bracketed paste mode when available. Wait for the write acknowledgement and a further 150 ms before Return. On updated Macs the daemon uses the paste and Return markers on mobile lines to hold the same reservation used for chat. The daemon acknowledges each part only once the PTY accepts all its bytes. Clear the draft after the Return acknowledgement. When a session switch or disconnect interrupts delivery, keep the unconfirmed line separately and show it in Terminal for manual recovery. A later `inputError` stops the stream and warns about partial delivery.
8. Select a task under any Mac in the sidebar. Use **Settings → Devices** to pair or forget a Mac. Choose **Edit** to reorder Mac sections on this device without switching the active task. Each iPhone and iPad pairs separately even with a shared Apple Account. Within each section the sidebar follows the Mac’s grouping, filters and row order. The status ring uses the active agent’s color. Input takes priority over work. On first load, existing replies are the baseline unless the Mac reports `done`. The backend gives each completed turn an ID that survives hook replay. iOS keeps the latest completion ID and unread flag per Mac and conversation in UserDefaults. Older Macs use the activity timestamp as a fallback. A delayed first preview establishes a baseline, and older timestamps cannot replace newer receipts. A new completion lights the green dot even if the Mac has already read it. Clear it once the matching completed turn loads and its revision renders in the foreground. For tasks, the transcript must show a completed turn ending after the host’s turn start. For standalone chats, a late receipt can match a rendered turn by its ID. The page acknowledges each revision after React commits the snapshot. Forgetting a Mac clears its receipts. Pinching changes the saved chat text size and reflows the transcript within its viewport. It loads standalone chats using the paired listener’s read-only chat RPC. An unchanged standalone chat returns only its sequence and an unchanged flag on updated hosts. Keep Chat and Terminal drafts in memory per Mac and task, even when multiple Macs report the same task ID. Chat delivery stays with its draft when switching tasks.
9. Request chat writing tools, slash commands and file suggestions through `POST /api/session-input/compose`. The Mac resolves the live task, CLI and worktree and returns a draft edit or ranked suggestions with insertion text. The phone owns presentation and selection and ignores stale results. These requests never send a message. For session actions open the authenticated event stream before sending `/api/session-command` and match the completion by its receipt key. Never automatically repeat a write. Removal requires the host’s plan and the same session IDs at confirmation.
10. Open **••• → Tabs** for the task’s [open tabs](07-browser.md). The Mac renders one viewport per task and sends HEVC over the paired TLS connection. On cellular, the client requests smaller frames at a lower rate. The host skips identical video frames and compresses large JSON responses with gzip.
11. Choose **Continue in Claude** or **Continue in Codex** in the task actions or the sidebar context menu. Confirming sends `handoff` with the session ID, recorded source agent and destination agent. For a running agent the host requires a confirmed idle state, an empty idle prompt, no outstanding question and a foreground process group matching the one recorded at launch. It waits for the replacement shell and checks that the launched agent holds the foreground before reporting success. If the agent fails to start, the peer gets a warning. An untouched replacement shell back at its prompt is retired so the peer can retry Start Task. A failed switch on a stopped task leaves it stopped. The Mac keeps its current selection. A changed agent replaces the mobile transcript and terminal while preserving the draft.

The Mac's existing paired-client authorization applies, including capabilities available to another Mac even where the iOS UI has no corresponding action. Pair only trusted devices. The phone does not receive the Mac's CLI sign-in files through the pairing exchange. A writable terminal gives the holder the privileges of its shell.

The native iOS viewer uses a text rendering of the VT screen. The daemon reports dimensions on attach. For older hosts, read the dimensions in the snapshot header, release the snapshot without downloading it, then attach again to catch up. Fall back to 80 × 24 when neither source supplies the grid. Local wrapping joins VT soft breaks, retains hard newlines and fits the text to the screen. Turn it off for column-aligned output. A truncated ring cannot reconstruct the entire screen or scrollback. Keep the Mac in charge of geometry and terminal responses. Ghostty and the vendored Synara pages on macOS are unchanged.

## Refresh and connection lifetime

The mobile transport shares one Tokio runtime. A short cache reuses authenticated HTTP/1 connections to the same address and certificate fingerprint. Each request still presents its own token. Only GETs and the two read-only chat RPCs can retry on a stale connection. Pairing, commands, streams and terminal upgrades use dedicated connections.

`GET /api/stream?changes=true` subscribes before the first snapshot. Updated hosts send change types and thread IDs without conversation bodies. Older hosts can send the ordinary event payload, which the mobile transport reduces to the same signals. Status changes fetch the session report without reloading the project or task lists. A chat thread event wakes only its selected conversation. The client coalesces bursts and requests a fresh list on reconnect, on a missed batch and every minute. A stream silent for 45 seconds is disconnected. Without a stream the client refreshes lists and retries every ten seconds, or twenty seconds if the Mac is unreachable.

`GET /api/session-status?sidebar=true` returns session states and the ordered folder and row IDs from the Mac’s unfolded sidebar. Reordering alone triggers a status event. Each device can collapse folders independently. A missing or null layout falls back to the received lists in their original order within each folder. An empty layout means the Mac has no visible rows. Clients that omit the query still receive the session states alone.

Only the visible conversation reads its revision. An unchanged revision keeps the existing snapshot. With a healthy stream, idle agent transcripts have a 15-second fallback and standalone chats a one-minute fallback. Active agents, recent sends and offline event streams use two-second checks because hooks do not cover every transcript append. A failed detail read backs off to ten seconds.

The Rust worker delivers changed terminal frames to Swift through a bounded asynchronous stream. Only the newest display frame is needed. It includes a cumulative count of acknowledged lines, so skipping intermediate frames preserves delivery acknowledgements. Switching views cancels the subscription. Input and raw PTY bytes are never coalesced.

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

The current Chat screen displays CLI transcripts and sends to the running agent. Standalone Synara chat threads have their own RPC model. Add a host-side allowlist for thread subscription, send, cancel and approval replies, with tests for stale grants and repeated requests. Keep CLI-specific behavior in the Mac adapters. This does not require an ACP migration or replacing the existing WebView.

For Simulator, consume Cascade's device stream on the host, packetize the video and return input through the device manager. For browser video over WebRTC, retain the existing paired-device permissions and tab handoff. Stop capture on dismissal or revocation. Validate orientation, scaling and viewport generation before accepting input. Do not send DOM contents, cookies or host socket tokens to a remote page.

## Acceptance checks for later phases

- Same-account and invited devices pair separately. Revoking one cuts its existing sessions without affecting the other.
- A phone going to sleep, switching networks or receiving a delayed offer never resubmits a command.
- A failed ICE attempt has a bounded timeout and a useful error. A slow viewer cannot stall Ghostty.
- Reconnecting while a CLI asks for approval cannot turn a previous reply into an answer for the new prompt.
