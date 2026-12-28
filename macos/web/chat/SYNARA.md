# The bundled page and Synara

One of the app's screens is a page made of [Synara](https://github.com/Emanuele-web04/synara)'s own web client (MIT), run
behind Cascade's native bridge and served on `cascade-chat://`: the Simulator tab's device panel. `ChatModelCatalog.js`,
Synara's model catalogue, is built beside it. Chats, the working changes and Pull Requests are no page: the app draws them
(`crates/cascade-chat-view`, whose `SOURCES.md` says what there is Synara's, and `macos/Scenes/PullRequests`), and only the folder's
name, `macos/Resources/ChatPage`, is left of the page chats were.

**Pinned commit:** `5f6ef87843675327a740eafb743483983a1e2671` (Synara 2.6.0) (see `vendor/synara/MANIFEST.json`).

## Layout

| Path | What |
|---|---|
| `vendor/synara/` | Synara's files, **verbatim**: `apps/web/src/…`, `packages/contracts/src/…`, `packages/shared/src/…`, `packages/profile-ui/src/…` (its logo and provider glyphs), the `package.json` of `shared` and `profile-ui` (their `exports` name the file a `@synara/<pkg>/<sub>` import is), `apps/web/src/index.css`, the Central icons the source names (`apps/web/public/central-icons-*`), its patches to the npm packages the source imports (`patches/`), `LICENSE`. Never edit them. |
| `vendor/synara/MANIFEST.json` | The commit, the shims, the npm versions Synara's lockfile pins, the packages it patches, and every vendored file's SHA-256. The build refuses an edited file. |
| `scripts/vendor-synara.mjs` | Copies the closure from a Synara checkout; `--check` verifies the tree byte for byte. |
| `scripts/synara-paths.mjs` | Import resolution shared by the vendor script and the build. |
| `src/shims/` | Replacements for Synara modules that reach its server, router or Electron. |
| `src/bridge.ts` | The native bridge (protocol below). |
| `src/device/main.tsx` | Entry of the device page: Synara's `DevicePanel` alone in the pane's Simulator tab (see "The device page"). |
| `src/storage.ts` | In-memory `localStorage` if the origin has none; otherwise the real one. |
| `src/styles.css` | Synara's `index.css` through Tailwind v4, then Cascade's overrides (system fonts, a transparent ground). |
| `src/modelCatalog.ts` | The model catalogue for the app (see below). |
| `build.mjs` | esbuild + Tailwind into `macos/Resources/ChatPage`: `DevicePage.*` and `ChatModelCatalog.js`. |
| `test/` | A DOM test of the page, over `harness.mjs`. |

## Commands

```bash
npm install
npm run build        # verify vendor hashes, bundle, write macos/Resources/ChatPage
npm test             # build, then the DOM tests
npm run typecheck    # src/ against the vendored modules
node scripts/vendor-synara.mjs --from <synara checkout> --check
SYNARA_CHECKOUT=<synara checkout> npm run vendor:check   # the same; --from defaults to $SYNARA_CHECKOUT
```

The build also refuses a file under `vendor/synara` that `MANIFEST.json` does not list.

## Taking a newer Synara

1. Check out the new commit in a Synara clone.
2. `node scripts/vendor-synara.mjs --from <clone> --commit <sha>`: it recomputes the runtime
   import closure of `src/` (following Synara's imports, stopping at shimmed modules and
   following the shims' own imports instead), copies it verbatim, and rewrites the manifest.
   It prints the npm packages the closure imports with the versions Synara's `bun.lock` pins;
   bring `package.json` to them.
3. `npm run typecheck && npm test`. A shim whose original changed its exports fails here; diff
   the original between the two commits and port the change into the shim.

The closure is computed from what `src/` imports, so using another Synara module is a matter of
importing it and re-running the script; the build stops with "Synara module not vendored" until
then.

## The model catalogue, for the app

`src/modelCatalog.ts` is built beside the page as `ChatModelCatalog.js`: Synara's catalogue
(`MODEL_OPTIONS_BY_PROVIDER`), its default per provider (Claude's is the alias `opus`, answered as
the model the CLI lists under it), and the merge Synara's picker runs over
what the CLI reported (`mergeDynamicModelOptions`), behind one global, `cascadeModelCatalog`. The
app runs it in JavaScriptCore (`Services/Chat/ChatModelCatalog.swift`) so a new chat's form lists
and a chat's message box list models as Synara does; no page loads it, and it reaches nothing.

The build evaluates the fixed tables exported by `src/modelTables.ts` once and bundles their
JSON into this script. This keeps the contract validators out of JavaScriptCore. The picker
still merges the CLI's live descriptors and calculates traits when the app asks for them.

## Shims

A shim lives at `src/shims/<area>/<path>` and replaces `<area>`'s module at that path wherever
it is imported (`web` = `apps/web/src`, `shared` = `packages/shared/src`, `contracts` =
`packages/contracts/src`, `profile-ui` = `packages/profile-ui/src`); `src/shims/npm/<pkg>.ts`
replaces an npm package. A shim that changes only a part of a `web` module takes the rest from
`~original/<path>`, Synara's own, which is then vendored too.

| Shim | Why |
|---|---|
| `web/nativeApi.ts` | Synara's `NativeApi` is a WebSocket RPC client (`wsNativeApi.ts`, `wsTransport.ts`) or Electron's preload. Here it is a proxy over the bridge: the methods listed below are forwarded as RPCs, a few are answered in the page, everything else rejects as unavailable. Cuts the whole transport out of the bundle. |
| `web/wsTransport.ts` | For the one export the device page's vendored `lib/binaryFrameSource.ts` uses, `makeSocketUrl`: Synara resolves it against its server; here the frame socket's loopback origin and launch token come in the page's context (`frameSocket`). The rest of Synara's transport, the JSON RPC socket, is not used: requests go through the bridge. Synara's `lib/deviceFrameSource.ts` and `lib/binaryFrameSource.ts` are vendored as they are. |
| `web/lib/central-icons.tsx` | Synara serves its icons as files under `/central-icons-*`; the app's scheme serves only flat html/css/js. The build inlines the vendored SVGs and the shim hands them out as `data:` URLs. Same exports. |
| `web/lib/icons.tsx` | Synara draws a fork with its branch glyph, which in Cascade is the session's branch. `GitForkIcon` is Cascade's own fork mark; same exports otherwise. |
| `web/wsNativeApi.ts` | Since 1.7.5 `lib/serverReactQuery.ts` reads the config and settings a WebSocket welcome carried before asking `server.getConfig` / `server.getSettings`. With no socket Synara's own functions answer null, and so does the shim, so the queries ask the bridge as before. Only the four functions the page imports: the original pulls the whole WebSocket transport into the bundle. |
| `web/components/device/useDeviceVideoStream.ts` | Restores frame dimensions when the Simulator tab reopens so touches land. Retries missing keyframes after 0.5 s with backoff up to 4 s so a still Simulator recovers after a lost frame. Remote capture keeps the socket and decoder active and paints frames even when WebKit hides the document. Keep the remote capture behavior when upstream fixes the first two issues. Same exports. |
| `contracts/model.ts` | Synara's file with three changes. Opus 4.5 is not listed, and Opus 4.7 and 4.6 have no fast mode, since Claude Code offers neither (Synara still does); and Claude's 400k auto-compact window is not offered, since the engine does not set it. Same exports. |
| `npm/@tanstack/react-router` | No router: one thread per page. `useParams` answers the page's thread (toasts scope by it), `useSearch` answers no search, the history goes nowhere (a push to `/settings` is told to the app as `openSettings`). |

`tsconfig.json` resolves `~/…` to `src/shims/web/…` first, then the vendored tree (and
`@synara/contracts/…`, with the contracts' own relative imports, to `src/shims/contracts/…`), as the build
does, so a shimmed module type-checks against its shim (a shimmed original is not vendored, unless its shim takes it from `~original/…`).

**Interface language.** Synara ships only its English catalogue, so the page draws English with no shim.

Build-level adaptations (no file changed): `import.meta.env.*` is defined (production, no
WebSocket URL); `new URL("./x.worker.ts", import.meta.url)` is emitted as `x.worker.js` beside
the page, as Vite does; an npm package Synara patches (`patchedDependencies`; none of those used now) is bundled from a patched copy under `.build/`, `node_modules` left as npm
installed it, and the build stops if a patch does not fit the installed version; the theme's font stacks are system fonts
(SF Pro, SF Mono) instead of Inter/Geist/JetBrains Mono from Google Fonts.

Everything else Synara does when its desktop bridge is absent (audio levels, diagnostics, the
desktop window material) it already does on its own: those modules run unchanged.

## Bridge protocol

A page posts to `webkit.messageHandlers.chat` and native calls functions on `window.nativeChat`; `src/bridge.ts` has every
event, push and request.

```ts
{ kind: "request", id: string, method: string, params: object }   // page → native: an RPC, answered by reply()
{ kind: "event", name: string, payload: object }                    // page → native: fire-and-forget

window.nativeChat.reply(id, { ok: true, result } | { ok: false, error: { message, code? } })
window.nativeChat.push(channel, payload)
```

A request id is `"<token>-<n>"`, the token random per page load, so a reply meant for an earlier load cannot settle a request
of this one. A request the app leaves unanswered rejects in the page with `{ code: "timeout" }`, and a later reply is ignored.
The page sends `ready` when it is up, and again after a reload; the app then pushes its `context`. It never navigates: a
link it is clicked on is an `openLink { url }`.

## The device page

`DevicePage.html` (`src/device/main.tsx`, same build, same scheme, no network but the frame socket below) renders
Synara's `DevicePanel` unedited, alone in the pane's Simulator tab: `mode="sidebar"`,
`runtimeMode="live"`, `isVisible` from the context's `visible`, `onClosePanel` emitting
`closePanel`. Synara's `useDeviceEventBridge` (vendored) feeds `deviceStateStore` from
`device.onEvent`, which the NativeApi shim subscribes to the `"device"` push. `device.*` requests are forwarded
(`DEVICE_FORWARDED` in `shims/web/nativeApi.ts`).

Native sends (`nativeChat.push`):

- `"context"` `{ threadId, appearance, surface?, locale, visible, remoteCapture? }`. `threadId` is the device owner
  (the session's worktree path) and is DevicePanel's `threadId`.
- `"device"`: one Synara `DeviceEvent` as its server pushes it on `device.event`:
  `{ type: "device.thread-state", state }` or `{ type: "device.open-pane-requested", threadId, udid, reason }`.

The page sends:

- events `ready` (native then pushes `context`; the panel reads the owner's state itself), `openLink { url }`
  (setup links), `closePanel`, and `error`/`log`;
- requests `device.<name>` for `list, boot, shutdown, attach, detach, getThreadState, tap, swipe,
  typeText, keyEvent, pressButton, screenshot, startRecording, stopRecording, describeUi`, the ones
  the panel calls (an agent reaches the rest through its tools): Synara's input as `params`, its result as the reply
  (the backend's `POST /api/device/rpc {method, params}`).

The video is Synara's frame socket, opened by Synara's own `lib/deviceFrameSource.ts`:
`ws://127.0.0.1:<port>/ws/device-frames?token=<token>&udid=<udid>`, the origin and token from the
context's `frameSocket`. Frames, geometry, touch errors, resyncs and live touches go over it as in
Synara; the page's CSP allows `connect-src ws://127.0.0.1:*` and nothing else.

`test/device.test.mjs` loads the page in happy-dom, pushes a context and device state, and checks
the picker, the `getThreadState` read, the frame socket's URL, the state version gate and `closePanel`.
