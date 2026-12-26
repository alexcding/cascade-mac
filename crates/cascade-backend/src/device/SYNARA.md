# The device layer and Synara

`src/device/` is a port of Synara's iOS Simulator device backend, and
`vendor/synara-device-helper/` is Synara's native helper, copied verbatim.

Pinned to Synara commit `566efb1b132b97a1d76e86229be8a177abb9e435`
(`vendor/synara-device-helper/MANIFEST.json` records it with every file's SHA-256, and
`tests/vendor.rs` fails when a vendored file differs from it), with the later device changes up to
`d419d5d40a2dd65214ddb43b59ed96f5e43951a8` ported on top: that commit ("release idle agent-booted
simulators after turns settle") is the only one since the pin to touch `apps/server/src/device/`,
`agentGateway/deviceTools.ts`, the helper or the device contracts. Its manager and tool changes are
in `manager.rs` and `tools.rs`, its tests in `tests/manager.rs` and `tests/tools.rs`; its
`ProviderRuntimeIngestion.ts` part, which tells the manager a turn settled, is `service.rs` and
the turn hooks in `integrations.rs` (see "Turn leases" below).

The helper itself is vendored from `c96b82879b4fe4b110133dac06ba6138a9d9761f` ("Keep simulator
control active across chats and reduce helper overhead", the helper as v1.6.0 ships it), and of
that commit's server changes these are ported:

- `xcodeBuildKey`'s cache: the helper's cache key (`xcodebuild -version` and the source digest) is
  reused for 15 seconds per `DEVELOPER_DIR` (`ios_simulator.rs` `xcode_build_key`), since every
  capability check before a native action asks for it. An answer is kept, not a promise, and a
  failure is not kept.
- A key that went down comes up: `press_key` (`manager.rs`) runs the whole press, down and up, on
  a task of its own, and `key_event` (`ios_simulator.rs`) the rest of a chord once its first event
  was delivered, so a dropped call takes neither with it (Synara's press runs to its end whoever
  stops waiting; its abort signal admits only a chord's first event).
- A background agent gets no video: an agent's attachment with no pane subscribed does not start
  the stream (`manager.rs` `bring_stream_up`); input and reads work without it, and the stream
  starts when a viewer subscribes.
- `HelperClient.dispose` asks the helper nothing (no `stream.stop`; the helper tears its stream
  down on SIGTERM), closes the frame socket, and does nothing a second time; an `attach` answered
  after disposal, and a stream's socket set up after it, are refused (`helper.rs`).

One helper per simulator, as `HEADER.md` describes Synara running them: `ios_simulator.rs` keeps
a helper for each udid (`State.helpers`), started on its first call and attached to that simulator
alone, with a start lock of its own, and retires it once the simulator is shut down through
Cascade, when a device listing shows it shut down or gone, as one shut down outside Cascade is, or
when no session holds it and nothing streams it (`DeviceBackend::release_device`).
Each records whether it streams (`State.streaming`), so several stream at once and a helper's
death is told for its own stream. With one helper shared by
every simulator, a call for one re-attached it between another call's attach and its input, so two
sessions on two simulators sent each other's touches to the wrong device and tore down the first
one's input connection under it (`each_simulator_has_a_helper_of_its_own_and_no_call_reaches_another`).
Not ported with it: `SimulatorHelperSession`'s per-session queue, the two-minute idle retirement
(a helper goes when its simulator is let go of instead) and the five-second release of a failed
attachment, the abort signals threaded through input, and the manager's disposal and switch
reworks.

The helper is now vendored from `bd36bdd5d0c3d212c1601f6b0bb02c38bd680219` (Synara 1.7.5). Since
`c96b82879` only two commits touched it, both in `FrameStream.swift`, `main.swift` and `HEADER.md`,
and its protocol only grew (`ready.protocolVersion` is still 1; the frame socket's records are
unchanged):

- `c7198db5d` live touches get their own input lane: the helper reads stdin on a thread of its own
  and runs HID methods on a queue of their own, so a drag does not wait behind a `describe-ui`.
  Nothing to port: `helper.rs` already matches replies by id, so they may come back interleaved.
  Its server half (`injectPaneTouch`, a per-device input chain) is not needed with one client.
- `49b79fb0a` frame pacing: hardware H.264 at a bounded bitrate, an 8-second keyframe interval
  (2 before), the newest surface coalesced rather than dropped, the encoder rebuilt when the
  source size changes, and frames scaled to at most 1600 px on the long edge (`stream.start`'s
  `maxDimension`, which Cascade leaves at the helper's default; input is in points, so it is
  unaffected). Ported with it: `stream.keyframe`, an in-place keyframe, is what
  `request_keyframe` (`manager.rs`) asks first, rebuilding the stream only when it fails
  (`DeviceBackend::request_keyframe`, `helper.rs`, `ios_simulator.rs`); with the longer interval,
  a resync would otherwise wait up to 8 seconds. With the higher bitrate, `transport.rs` takes
  `a2f5ce792`'s smaller viewer queue (4 frames) and socket budget (512 KB), so a slow pane sheds
  frames rather than lagging. Not ported: the touch-move coalescing and the cached capability
  probe on the input path, and the frame socket's geometry and touch messages, which only
  Synara's browser pane uses.

`a2f5ce792`'s settle half: `observe` (`manager.rs`) no longer settles twice. A change grace that
read the same screen throughout (every read succeeded) is the settle when the quiet window asked
for fits inside it, and is reported settled and unchanged; a grace that saw the change hands that
read to `wait_for_settle_from`, which starts from it after one poll instead of the start delay
and a read of its own. A quiet window longer than the grace still settles in full.

`4a2557192` boot before an app is put on a device: `device_install`, `device_launch` and
`device_open_url` call `ensure_booted` (`manager.rs`) first, which boots the target if it lists as
shut down and joins a boot already running here (`boots_in_flight` keeps each boot's outcome, so
two tools reaching a booting device start one boot); past the cap it is an error naming the
devices that hold the slots. As in Synara, a boot is not its caller's: it runs on a task of its
own (`run_boot`) that every caller waits on, the one that started it too, so a caller that goes
away cancels nothing and leaves no half-made boot to the others; the waiters are answered only
once the device is recorded as Cascade's. A caller joins a running boot before it believes the
listing, since simctl lists a device as booted before `bootstatus` says it is.

## Vendored helper

`vendor/synara-device-helper/` is `apps/server/native/device-helper/` (`build.sh`,
`device-helper.sb`, `HEADER.md`, `Sources/*`, `Tests/*`) plus the repository's `LICENSE`. Never
edit these files: to take a newer helper, copy the folder again from Synara, regenerate
`MANIFEST.json`, update the pin and `cache::VENDORED_FILES` if files were added or removed, and
update the revision `tests/vendor.rs` pins (Synara's `readDeviceHelperSourceRevision` over the new
tree; Node computes it).

The files are compiled into the crate (`cache::VENDORED_FILES`, `include_bytes!`) and written out
at first use to `<cache root>/<key>/source/`, where `build.sh` compiles them and the sandbox
profile is read from. No app-bundle resource is involved.

## File map

| Rust (`src/device/`) | Synara |
|---|---|
| `contracts.rs` | `packages/contracts/src/device.ts` (types only) |
| `backend.rs` | `apps/server/src/device/DeviceBackend.ts` |
| `ios_simulator.rs` | `apps/server/src/device/IosSimulatorBackend.ts` |
| `helper.rs` | `apps/server/src/device/helperClient.ts` (and the JSON-RPC stdio framing of `packages/shared/src/jsonrpc-stdio.ts` it uses) |
| `sandbox.rs` | `apps/server/src/device/helperSandbox.ts` |
| `capabilities.rs` | `apps/server/src/device/helperCapabilities.ts` |
| `cache.rs` | `packages/shared/src/deviceHelperCache.ts` |
| `frame.rs` | `packages/shared/src/deviceFrame.ts`, the envelope codec of `packages/shared/src/frameTransport.ts`, `packages/shared/src/lengthPrefixedRecords.ts` |
| `process.rs` | `apps/server/src/processRunner.ts` (`runProcess` with `allowNonZeroExit`) |
| `ui_targeting.rs` | `apps/server/src/device/uiTreeTargeting.ts` |
| `tree_targeting.rs` | `packages/shared/src/uiTreeTargeting.ts` |
| `ui_snapshot.rs` | `apps/server/src/device/deviceUiSnapshot.ts` |
| `logs.rs` | `apps/server/src/device/deviceLogs.ts` |
| `catalogue.rs` | `apps/server/src/device/deviceTypeCatalogue.ts` |
| `boot_ownership.rs` | `apps/server/src/device/bootOwnership.ts` |
| `manager.rs` | `apps/server/src/device/DeviceManager.ts` (and the contract's `ThreadDeviceState`, `DeviceBootResult`, `DeviceEvent`) |
| `tools.rs` | `apps/server/src/agentGateway/deviceTools.ts`, plus the device line of `harnessPolicy.ts` |
| `transport.rs` | `packages/shared/src/frameTransport.ts` (`FrameTransport`) and `apps/server/src/device/deviceFrameTransport.ts` |
| `frames.rs` | `apps/server/src/device/deviceFrameRoute.ts` |
| `routes.rs` | `apps/server/src/device/wsDeviceHandlers.ts` |
| `service.rs` | `apps/server/src/device/Layers/DeviceService.ts` |
| `tests/fake.rs` | `apps/server/src/device/FakeDeviceBackend.ts` |
| `tests/*.rs` | the matching `*.test.ts` files, where they test logic |

## Deliberate differences

- **A reboot outside Cascade does not wedge the helper.** `boot` drops the helper's attachment as
  `shutdown` does, since a shutdown made elsewhere (`xcodebuild test`, `simctl`) left it bound to a
  boot that is gone. An `attach` that times out replaces the helper process and is asked once more
  (`ios_simulator.rs` `replace_helper`): a helper that lived through a reboot was seen to stall on
  attach for good, behind a message blaming the sandbox. Synara lets both stand.
- **A stream the helper ends by itself comes back.** Before input the helper compares CoreSimulator's
  `lastBootedAt`, which also moves with no reboot; when it moved, the helper ends its stream, attaches
  again and starts no other, and the pane kept an old picture until its tab was switched. The frame
  connection closing with nobody here having ended it is now told as an interruption (`helper.rs`
  `on_stream_end`), which the manager already answers by starting the stream again. A helper that died
  is told by its exit alone.
- **The panel's RPC and frame socket.** Synara's panel talks to its server over the WebSocket RPC
  (`wsDeviceHandlers.ts`); here the app forwards those calls to `POST /api/device/rpc {method,
  params}` (`rpc.rs`, which calls the same handlers as `routes.rs`; a `threadId` is the owner, and
  states and boots are respelled as Synara's). The frame socket is Synara's own, `GET
  /ws/device-frames` (`frames.rs`, `deviceFrameRoute.ts` with `DeviceFrameTouches`), on the backend's
  loopback port; Synara admits it by its auth, Cascade by a token made at launch, which the app
  hands the page (`POST /api/device/frames` → `{origin, token}`).
- **A paired phone's line shares the relay** (`frames.rs` `relay`, `remote/live.rs`), with a `Pace` the panel's
  socket has not: it says of each frame that it was shown, and past a quarter of a second behind its backlog goes
  (`transport.rs` `skip`) and a keyframe is asked for.
- **Each SPS says no frame is reordered.** `low_latency.rs` gives the helper's SPS a VUI with
  bitstream restrictions when frames are published: WebKit's decoder otherwise holds each frame
  until the next arrives (Chromium does not), and a still screen never shows.
- **A viewer's socket is two queues.** Synara hands frames straight to the WebSocket until 512 KB
  is waiting there, and only then applies its 4-frame queue. `transport.rs` keeps the first part as
  `outgoing`, which no cap drops from, and the second as `queue` (`tests/transport.rs`). An earlier
  port applied the 4-frame cap to everything waiting for the writer, so a writer a few frames late
  lost frames Synara delivers, and the pane could stop on an old screen.
- **Names.** Cache root `~/Library/Caches/Cascade/device-helper/<key>/` (override
  `CASCADE_DEVICE_HELPER_CACHE`), with the sources beside the binary in `<key>/source/`; the binary
  keeps Synara's name, `synara-device-helper`, since `build.sh` writes it. Sandbox opt-out
  `CASCADE_DEVICE_HELPER_NO_SANDBOX`. 
  Boot ownership in `<data>/device/boot-ownership.json`. The boot source a Cascade boot reports is
  `cascade`, and user-facing text says Cascade where Synara said Synara.
- **Processes go through Cascade's seams.** Short commands (`simctl`, `xcodebuild`, `xcode-select`,
  `sips`, `plutil`, `PlistBuddy`, `build.sh`) run through `cli` (`process.rs`), so they are
  resolved, grouped and timed out as every other command and scripted with
  `cli::ScriptedRunner` in tests. A failed command carries its stderr (or how it ended), not its
  stdout. The helper and its `--probe` are started through the chat engine's `Spawner`
  (`chat::CliSpawner`; `ScriptedSpawner` in tests). `simctl io recordVideo` has a seam of its own
  (`RecordingSpawner`), since it needs SIGINT, which `Spawner` cannot send.
- **Frames are broadcast.** `attachStream(udid, onFrame)` became `attach_stream(udid)` plus
  `subscribe_frames()`, a tokio broadcast of `{udid, frame}`, so the pane and the backend can both
  read one stream; `onStreamInterrupted` became `subscribe_interruptions()`.
- **Cancellation.** `typeText`'s `AbortSignal` is dropping the future, which stops it before the
  next chunk. Likewise a tool call's: dropped while it waits out an idle poweroff, it never reaches
  the device (Synara's `signal.throwIfAborted()` after admission), and its guards end its activity
  and its device use.
- **Coalescing.** Synara shares in-flight promises (`helperStart`, `helperCompilation`, the device
  list); the port holds an async lock for the same span, and the device list cache is invalidated
  by a generation that every mutating simctl command bumps. The keyboard-layout and executable
  caches keep answers rather than promises, so two first asks at once may both run.
- **Helper exit reason.** A Node exit reports code and signal; the `Spawner` reports only the code,
  so a signal reads `code=null, signal=unknown`.
- **Strings and order.** Lengths and clipping count characters, not UTF-16 units. JSON objects
  are read in key order rather than insertion order (`serde_json` without `preserve_order`), which
  only affects the order of runtimes in a device listing.
- **Owner, not thread.** The manager keys an attachment by its owner's working folder, not by chat
  thread: a chat's worktree (or folder), a terminal agent's working folder. Every agent working in
  one session shares the state that session's Simulator pane shows (`tools::owner_of`). The state
  is `{owner, version, attachedDeviceUdid, attachPhase, devices, agentActive, availability,
  lastError}`; the boot cap's candidates are `cascadeBooted`. A removed worktree is Synara's
  `handleThreadRemoved`, and so is a deleted chat: its `chat:<id>` owner always, its folder owner
  only when no other chat or session works there (`service::chat_removed`).
- **One task owns the manager's state** (Cascade's convention for engines): each stretch Synara runs
  between two `await`s is one step sent to that task, and the idle-shutdown timers are its
  deadlines. A viewer that subscribes marks its device wanted before it returns, so one that leaves
  at once stops the stream rather than racing its start. An idle poweroff under way, or the boot restoring
  one, is a `watch` in the state that consumers wait on (Synara's `idleShutdowns` promises), and
  the `finally` that ends a device call or an agent's activity is a guard whose `Drop` sends the
  step, so a dropped call still ends.
- **No approval gate on the tools.** The CLI's own permission prompt asks before an MCP tool runs,
  so the `DeviceApprovalRequired` path and its description sentence are gone. A chat caller still
  needs a running turn (Synara `requiresActiveTurn`); a terminal has none to check.
- **Turn leases.** A device an agent tool used stays leased to the caller's turn until it settles,
  and an agent's attachment alone keeps nothing up (Synara `agentDevicesByTurn`, d419d5d40). A
  turn is `AgentTurn { holder, id }`, the holder being the caller (`chat:<thread>`,
  `run:<run id>`) rather than the owner, since several callers share one owner; the leases live on
  the owner's attachment and go with it. Synara's ingestion ends the exact turn whose terminal
  event it saw; Cascade learns a turn settled without the chat engine's help:
  - **A chat**: the engine's `thread.session-set`, `thread.turn-diff-completed` and
    `thread.deleted` events, watched in the engine's `publish` (`service::releasing_devices`),
    send the backend to ask which turn runs now; every other turn the chat holds is released
    (`end_agent_turns_except`), but only turns that leased a device before the check began
    (`lease_mark`), so a late check never ends a newer turn. A deleted chat releases all its turns.
  - **A terminal agent**: its turn hooks. `UserPromptSubmit` (`/api/hooks/turn-start`) starts a
    turn for the run, `Stop` (`/api/hooks/turn-done`) ends it. A run whose agent never reported a
    turn (hooks not installed) leases nothing: its device's idle grace starts when its last device
    call returns, as Synara's call with no `callerTurnId`. A turn-start that finds a turn still
    held ends that one, its `Stop` lost, and so does `SessionStart` (`/clear`, `/resume`, a
    relaunch). Claude runs no `Stop` after an Esc interrupt, and the backend does not hear a
    terminal exit (cascade-ptyd tells the app), so a terminal's lease also lapses a grace
    (`DEVICE_IDLE_SHUTDOWN`) after the last device call of its turn (`DeviceUse.lapses`); the
    device then idles off after the usual grace, unless another call of the turn leases it again.
    A removed session's worktree drops its owner's leases with it.
  - A call admitted for a turn that settled before the call was counted would keep a lease no end
    is coming for; the tool call ends it itself when it ends, returned or dropped
    (`service::SettleCheck`).
  - A restoration after an idle poweroff runs on a task of its own that the waiting calls await, and
    a dropped boot gives its slot and its in-flight mark back (`BootGuard`), so a call cancelled
    mid-boot leaves nothing held.
- **The device helper's sources are not looked up** (`resolveDeviceHelperSourceDir`,
  `SYNARA_DEVICE_HELPER_SOURCE_DIR`): they are embedded.
