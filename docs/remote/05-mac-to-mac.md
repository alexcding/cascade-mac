# Mac to Mac: see another Mac's sessions

Status: **phases 1–4 built**: the backend in `crates/cascade-backend/src/remote/`, the app in `macos/Services/Remote/`, Settings → Remote and the sidebar. Decided 2026-10-29. This comes before the phone app in
[03-architecture.md](03-architecture.md) and replaces its iCloud pairing for now. The remote
listener, its allowlist and the terminal bridge are shared with that design.

## What it is

A Mac running Cascade (the *host*, e.g. a Mac mini) lets another Mac running Cascade (the
*client*) see its agent sessions. The client's sidebar gets one section per paired Mac, under
Pinned and Projects:

```
Pinned
  remote-pairing
Projects
  ▸ cascade-mac
mac-mini                      ●
  release-0.3.2      cascade-mac
  flaky-ui-tests     cascade-mac
```

Clicking a remote session opens its chat. Everything runs on the host: its `claude` and
`codex` sign-ins and limits, its disk, its `gh`/`git`/SSH credentials. The client sends only
what the person types and approves, and no credential crosses between the Macs.

## Decisions

| Decision | Why |
|---|---|
| **Pair once on the local network, with a 6-digit code.** No iCloud, no Developer team | Works between Macs on different Apple IDs and in ad-hoc ⌘R builds. iCloud and pairing links are later ways into the same sessions |
| **The network never grants trust.** TLS with a pinned certificate and a token on every request, on the LAN too | Off-network access (a VPN, SSH) is then only another address, with no change to the security model |
| **The code is checked with SPAKE2** (RustCrypto `spake2`) | Someone watching the network learns nothing and cannot guess the code offline; one online guess per attempt, and the host ends pairing after 3 wrong ones |
| **One session per paired client, revocable on its own** | Fixes N3 of [01-requirements.md](01-requirements.md). The host keeps a hash of each token, never the token |
| **A separate listener with an allowlist**, as in 03 §2 | The loopback router has no auth and trusts its callers; exposing it is a shell on the Mac |
| **The client's own backend is the client.** It pairs, holds the token and pinned certificate, and proxies to the host; the app reaches a remote Mac through its own loopback `APIClient` | SPAKE2 and pinned rustls already live in Rust; `APIClient` stays loopback-only (`APIClient.swift:86-91`); "the app reaches the backend only through `APIClient`" stays true; one place holds secrets |
| **Remote sessions get their own sidebar section and model**, not merged into Pinned or Projects | The local models stay unaware of other Macs. A remote section is added beside them |
| **Read-only first** | Auth and the allowlist ship before anything that changes the host |

## Pieces

```
 Client Mac (Cascade)                                Host Mac (Cascade)
 ┌────────────────────────────────┐                ┌──────────────────────────────────┐
 │ Sidebar: RemoteHostSection     │                │                                  │
 │   └ RemoteSessionsModel        │                │                                  │
 │ APIClient (loopback) ──────┐   │                │                                  │
 │ Rust backend               ▼   │                │ Rust backend                     │
 │   remote::peers ───── TLS + token ─────────────►│   remote::listener (TLS, port P) │
 │     proxy, event relay     │   │  LAN / VPN     │     auth ► allowlist ► handlers  │
 │     pairing (SPAKE2) ──────┘   │                │     /pair (SPAKE2, while open)   │
 │ NWBrowser _cascade._tcp ◄──────┼── Bonjour ─────┤ DNSServiceRegister (Swift)       │
 └────────────────────────────────┘                └──────────────────────────────────┘
```

### Host: the listener (`crates/cascade-backend/src/remote/`)

- Off until Settings → Remote → "Allow other Macs" is on. Then a second axum server on
  `[::]:P` with rustls: `P` is picked on first enable and stored, so a client's saved address
  stays valid across restarts.
- Certificate: `rcgen` self-signed, CN `cascade-<instanceId>`, key and certificate in
  `cascade.db` settings (same trust level as `jira_api_token`; Keychain later).
- At most 48 connections at once and 12 from one address. Each must finish its handshake within 10 seconds
  and send each request's headers within a minute, so a peer without a token cannot hold the app's descriptors.
- Every route but `/pair/*` requires `Authorization: Bearer <token>`. The middleware hashes
  the token (SHA-256) and looks it up in `remote_clients`; unknown or revoked is `401`.
- The allowlist is its own `Router` naming each path and the same handler `build_app` uses.
  It never falls through to the loopback router. A `remote_contract` test lists it.

Read-only allowlist (phase 1):

| Route | Note |
|---|---|
| `GET /api/backend/health` | `instanceId`, name, version, capabilities |
| `GET /api/tasks` | the sessions |
| `GET /api/projects` | for each row's project label only |
| `GET /api/stream` | filtered to `Tasks`, `ChatThread`, `ChatShell`, `ChatRemoved`, and `Reload` (sent when the client fell behind, so it reads again) |
| `POST /api/chat/rpc` | filtered by method: `orchestration.getShellSnapshot`, `orchestration.getThreadDetailSnapshot`, `orchestration.getTurnDiff`, `orchestration.getFullThreadDiff`, `orchestration.getInlineVisual` (a visual the chat's agent showed), `chat.listThreads`, `chat.providerStatuses`. Every other method is `403`, so no `dispatchCommand`, `projects.readFile` or `attachments.*` |
| `GET /api/session-asks`, `POST /api/session-answer` | what a session's agent asks, held until it changes, and the person's answer to it; the answer to a chat's own request too (`{thread, id, generation, decision or answers}`), only while it waits and only with what it offered |
| `POST /api/session-input/send` | a message for a session's agent, which this Mac types into the CLI, once for its `id` |
| `POST /api/session-input`, `GET /api/session-completions` | the draft in a session's message box, and the commands and files it completes |

`remote_clients` (in `schema_durable.sql`): `id`, `label` (the client Mac's name),
`token_sha256`, `created_at`, `last_seen_at`. Revoking deletes the row and ends that client's
open stream. `remote_host` holds the one certificate and key (DER), whether the listener is on,
and its port.

### Pairing

1. On the host, Settings → Remote → Show Code shows a 6-digit code, and while it shows `/pair`
   answers (a request to it when no window is open is refused before its body is read, and its
   body must arrive within 10 seconds). Done, a successful pairing, 5 minutes, or 3 attempts used
   with none still pending (an exchange is pending for 30 seconds) end it. The app advertises
   `_cascade._tcp` with Bonjour (`DNSServiceRegister`; TXT `id=<certificate SHA-256>`,
   `name`, `host`, `port`) whenever other Macs may connect, not only while the code shows, so a
   paired Mac finds the host again after its address or port changed (`remote-host` tells the
   app when the listener goes on or off).
2. On the client, Settings → Remote → "Add a Mac…" lists what `NWBrowser` finds. Picking one
   and typing the code sends `POST /api/remote/peers/pair {address, code}` to the client's own
   backend.
3. The client backend opens TLS to the host, accepting any certificate whose key the server
   holds *for this first request only*, and records its fingerprint. It sends its SPAKE2
   message (`POST /pair/start {message, label}`); the host answers with its own and a session
   id. Each `/pair/start` is one of the window's 3 attempts.
4. Each side proves it has the SPAKE2 key with an HMAC over both messages and **the certificate
   fingerprint as it sees it**: the client first (`POST /pair/finish {session, proof}`, on a
   connection pinned to the fingerprint it recorded), then the host in its answer. A machine in
   the middle shows the client a different certificate, so the client's proof does not match
   what the host computes and the host refuses it (`403`).
5. Only after the client's proof checks does the host create a `remote_clients` row and answer
   with the token, its name and its own proof, over that pinned connection. The client checks
   the host's proof, stores a `remote_peers` row (`id` = the host's certificate SHA-256, which
   lasts across its restarts, unlike the backend's per-launch `instanceId`; `name`,
   `addresses`, `token`), and pins that certificate from then on.

The host keeps the client and sends the token before the client has checked the host's proof,
so an answer lost on the way leaves the host listing a Mac with no token until it is revoked.
A Mac pairing again sends the token it holds (`replaces`, over the pinned connection); the host
revokes that old client only when the new token is first used, so a re-pairing whose answer was
lost leaves the old pairing working. The listener holds at most 32 connections: at most 8 from one
address, and at most 24 from one global IPv6 /64 (link-local and IPv4 count by address alone).
Accepted for v1.

`/pair/start` and `/pair/finish` are the only listener routes without a token, and answer only
while the window is open. A right proof closes the window; so do closing the sheet, 5 minutes,
and the third failed attempt. Three `/pair/start`s use the window up even if none finishes:
the host hears `remote-pairing` whenever the window opens, closes, pairs a Mac or is used up,
and reads `GET /api/remote/pairing` (`{open, attemptsLeft, seconds}`) to show it.

### Client: peers and the proxy

- `remote::links` runs one task per paired host: it keeps the host's `/api/stream` open,
  trying its stored addresses side by side, the one that last answered first, and drops a stream silent for 45 seconds (the host sends a
  keep-alive every 15). It tries once at start and after pairing; a stream that ends is opened
  again at once, which hears why, and then for about a minute at growing pauses (`links::AGAIN`), so a Mac that
  woke or changed network is back by itself. After that nothing tries an unreachable host on a timer: only
  Settings → Remote, while it is open, through `POST /api/remote/peers/{id}/connect`
  `{address?}` (on opening, and when Bonjour sees the host, at the address it resolves). A `401` means this Mac was revoked there, and another certificate at
  the address means the Mac there is not the one paired (its data was reset, or another took
  the address): either way the link stops. A revoked host takes pairing again; a changed one
  is tried again at an address Bonjour resolves for its `id` (DHCP and sleep change addresses),
  which goes first among its addresses (at most four).
- Loopback routes for the app (to be added to `Routes.swift` in phase 4):
  - `GET /api/remote/peers`: each paired host's `id`, `name`, `addresses` and `reach`
    (`connecting`, `online`, `offline`, `revoked`, `changed`).
  - `POST /api/remote/peers/{id}/connect` `{address?}` → `{reach}`: try it again, for
    Settings → Remote; one online, being reached or revoked is left as it is.
  - `DELETE /api/remote/peers/{id}`: forget it, and stop its link.
  - `GET /api/remote/peers/{id}/tasks`, `GET /api/remote/peers/{id}/projects`,
    `POST /api/remote/peers/{id}/chat/rpc`: forwarded to the host as they are, over a
    pinned connection kept from the last request ("One pipeline" below); the host's answer comes back with its status, `404` for a Mac not
    paired, and `502` when no address answers. A large answer may take as long as it keeps
    coming (15 seconds at most between pieces, 64 MiB at most). The host's own lists decide what passes.
- **One pipeline**, for the phone and for another Mac: `client.rs`, `pool.rs` and `delta.rs` are compiled into both.
  - *Addresses*: where the host last answered has a second to itself, then the others start 0.15 seconds apart
    (`pool::ways`), and the first to show the pinned certificate is kept (`pool::race`).
  - *Connections*: making one takes three trips to the host and back, and asking over one kept takes one. Four at
    most are kept to a host, for 50 seconds after the last answer (`pool::OLD`; eight seconds to an older Cascade),
    and as many are made beside the event stream as it opens (`pool::ready`), for the lists asked for next. A read
    whose connection is lost is asked once more, and one not answered in two seconds over a kept connection is asked
    over a new one. A command takes only a connection used in the last eight seconds, and is asked again only when
    it never left (`client::Unsent`), so it is never done twice.
  - *Reads*: a read names the answer the reader has by its hash (`x-cascade-have`), and a host that still has that
    one sends what changed (`x-cascade-delta`) with the hash of the whole (`x-cascade-whole`), which the reader
    checks; anything amiss is asked for again whole. Measured on an 18 MB transcript: 0.2 KB an update, 131 KB
    before (both compressed).
  - *Pace*: a read of a conversation with `wait=<seconds>` is held, ten seconds at most, until there is something
    newer than `since`, so the reader asks again at once. An older Cascade ignores all of this: it is read whole,
    every two seconds, which `pool::exchange` sees to.
  - *Events*: `client::Events` follows a host's stream and gives one up after 45 seconds of silence.
  - *Measured*: `remote/bench.rs` times all of this over imitated Wi-Fi, mobile data and a weak signal. Run it before
    and after a change here.
  - What differs: a phone asks its stream for what changed and not for its contents (`changes=true`), and may come
    through a tunnel (`roads.rs`); a Mac is told the contents of the host's chats as they are written.
- Events: what the host's stream carries comes back as `Event::Remote { peer, relayed }`
  (`{"type":"remote","peer":…,"relayed":{…}}`), and a change in whether it answers as
  `Event::RemotePeer { peer, reach }`.

Host-side loopback routes: `GET /api/remote` (on or off, port, fingerprint),
`POST /api/remote/enable` and `/disable`, `GET /api/remote/clients`, `DELETE /api/remote/clients/{id}`
(revoke), `POST /api/remote/pairing` (open the window; returns the code) and `DELETE` (close it).
Client-side, from phase 2: `GET /api/remote/peers`, `POST /api/remote/peers/pair
{address, code, label?}`, `DELETE /api/remote/peers/{id}`. Events: `remote-clients` when a Mac
pairs or is revoked, `remote-peers` when this Mac pairs with or forgets one.

### App

- `Services/Remote/`: `RemoteService` (the loopback routes), `RemoteBonjour` (the advertiser,
  `DNSServiceRegister`, and the browser, `NWBrowser`; TXT `id`, `name`, `host`, `port`, so no
  resolve is needed), `RemotePeersStore` (the paired Macs and each one's sessions and chats, read
  when it comes online and kept by the relayed `tasks`, `chat-shell` and `chat-removed`).
- Sidebar: one section per paired Mac after Chats, headed by its name and, when it is not
  answering, why. Its sessions are listed, not opened: their terminals and transcripts are the
  other Mac's, and the listener serves neither (a follow-up could allow the transcript read). Its
  chats open read-only (`.remoteChat(peer:thread:)`), on the chat screen's page, through a
  `ChatServiceBackend` on `POST /api/remote/peers/{id}/chat/rpc`; only a web link the page names
  is followed, never a file.
- Commands (`remote/commands.rs`, `AppViewModel.performRemoteCommand`): a paired Mac may rename, start, remove,
  fork, hand off and create sessions here. **Continue in…** sends `handoff` with `from` and `cli`. The host verifies
  the recorded agent and refuses a busy session or a pending question before stopping its shell. The new
  agent runs on the same Mac in the same worktree, with the handoff recap prepared there.
  `create` takes the branch as it was typed: this Mac's backend names it for git (`local::branch_name`).
  A peer can also make a project. `folders` lists one of this Mac's folders, `detect` reads
  what one holds, and `create-project` makes it from the fields New Project asks for
  (`RemoteProjectService.fields`), never a command it would run (a worktree
  setup script, a custom IDE's). Its folder may be one there, a new one, or a clone (`clone-project` with `cloneRepo`: `owner/repo`
  or an address, cloned with that Mac's own git sign-in, `routes.rs` `clone_project`; an op of its own so an older
  Cascade refuses it rather than make an empty project). Its folder's right-click Project
  Settings… reads it (`project`), changes what `RemoteProjectService.changed` names (`update-project`: never its folder
  or a script) and deletes it (`delete-project`), its sessions there first, as that Mac's own Delete Project does.
  A project made, changed or deleted here is told
  as a `sync` with no scope, which the stream carries so the other Mac's section follows.
- **Hand Over to <Mac>** (`remote/handover.rs`): a session of this Mac's goes to a project of the paired Mac's with the
  same GitHub repository (the projects list carries `repo`). Only the session moves, never a project. The app stops its
  agent here, as Continue in… does; this backend bundles a commit of the working tree, made in an index of its own,
  whose parent is the branch's commit (`refs/cascade/handover/<id>/work`, the one reference), leaving out what that Mac has
  (`/api/handover/basis`), and sends it in pieces (`/api/handover/piece`) straight to that Mac's backend. There
  `/api/handover/adopt` makes the branch (brought up to it when an older copy is checked out nowhere, another name
  when it has diverged or is checked out), a session on it, lays the work over its worktree as uncommitted changes, then
  runs the setup script, and keeps the recap (`handoff::recap`, told it came from another Mac) as the session's first
  stay, so later agents hear it too, and as the handoff its agent is given at launch (corrected when the work could not
  be laid over). An `adopt` whose answer was lost is asked again, and that Mac gives the answer it kept
  (or says it is still taking it in), never a second session. A session midway through a rebase, a merge, a cherry-pick
  or a revert is not handed over. This Mac then asks it to `start`. Nothing goes through
  GitHub; files git ignores stay here. The session here is kept, stopped, for the person to remove.
- Settings → Remote (`RemoteSettingsViewModel`): allow other Macs, show a pairing code (with this
  Mac's address for Pair by address), the Macs that can see this
  one with Remove, the Macs this one shows with Forget, and nearby Macs not paired with Pair….
  While the section shows, Bonjour runs, and each paired Mac not answering is tried once, and
  again at each address Bonjour sees it at. Nothing tries it on a timer.
- `App-Info.plist`: `NSLocalNetworkUsageDescription` and `NSBonjourServices = [_cascade._tcp]`.
  macOS asks for local network access once, on both Macs.

- **A terminal's size.** One terminal, one grid, two windows: it has the grid of the Mac using it. The other Mac asks for
  its own (`fit-terminal` with `cols` and `rows`, 20–500 by 5–300) when it attaches, its window is resized, or it is clicked, typed or scrolled
  in there; never while it already has it. The Mac it runs on takes its own back when someone there opens the session, uses its terminal, or brings
  Cascade forward with it on screen. Until then its window shows the other's grid, with room left over or cut short. A Mac too old to
  know the command refuses it, and its terminals keep its own size.
- **Its context pane** can be worked from here: `open-tab`, `close-tab` and `go-tab` ([07-browser.md](07-browser.md)).

## Plan

Each phase ends with its tests green and an independent review before the next.

| Phase | Work | Exit |
|---|---|---|
| 1 Listener | `remote/` module: certificate, `remote_clients`, rustls listener, token middleware, allowlist, the chat RPC and stream filters; host loopback routes. Tests: no token → 401, revoked token → 401, an existing loopback route → 404 on the listener, a filtered RPC method → 403, an allowlisted route answers over TLS | `cargo test` proves a request needs a valid token and reaches only the allowlist |
| 2 Pairing | `/pair` with SPAKE2 and the fingerprint MACs; pairing window and attempt limit; client `remote_peers` and `POST /api/remote/peers/pair`. Tests: two backends in one process pair; a wrong code fails, and the third ends the window; a different certificate in the middle fails | Two backends pair in a test with no app |
| 3 Client proxy | `remote::peers` connections, the proxied routes, `Remote` and `RemotePeer` events, reconnect | The client backend lists the host's sessions and relays its events, in a test |
| 4 App | Bonjour advertise and browse, Settings → Remote, the sidebar section, the read-only chat | On two Macs on one Wi-Fi: pair with the code, see the Mini's sessions, open one's chat |
| Later | Act on remote sessions (reply, approve, stop), the terminal bridge (03 §6), VPN addresses, pairing links, iCloud pairing, Keychain for tokens | |

## Open questions

1. Does anything on the host need to show that a client is watching (a dot in the toolbar)?
2. Should "Allow other Macs" stay on across restarts? The plan assumes yes once enabled; only
   *pairing* is limited to the sheet being open.
3. Decided: a stream that is up stays open; an unreachable Mac is tried again only from
   Settings → Remote (on opening it, and when Bonjour sees the Mac), never on a timer.
4. Follow-up outside this work: the loopback router checks no `Host` header, so a page that
   rebinds its DNS name to 127.0.0.1 can read GET routes. It already could read `/api/tasks`;
   the remote proxy adds the paired Macs' sessions. A loopback-wide `Host` allowlist fixes both.
