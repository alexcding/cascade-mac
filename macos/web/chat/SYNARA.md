# The bundled pages and Synara

Three of the app's screens are pages made of [Synara](https://github.com/Emanuele-web04/synara)'s own web client (MIT), run
behind Cascade's native bridge and served on `cascade-chat://` with no network: the Simulator tab's device panel, Pull
Requests, and the working changes. `ChatModelCatalog.js`, Synara's model catalogue, is built beside them. Chats are no page:
the app draws them (`crates/cascade-chat-view`, whose `SOURCES.md` says what there is Synara's), and only the folder's name,
`macos/Resources/ChatPage`, is left of the page they were.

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
| `src/diff/` | Entry of the Changes page (see "The Changes page"). |
| `src/modelCatalog.ts` | The model catalogue for the app (see below). |
| `src/pullRequests/` | Entry of the Pull Requests page: Synara's code review page (see "The Pull Requests page"). |
| `build.mjs` | esbuild + Tailwind into `macos/Resources/ChatPage`: the three entries (`DevicePage.*`, `PullRequestsPage.*`, `DiffPage.*`) in one build, sharing chunks. |
| `test/` | A DOM test of each page (`device`, `pull-requests`, `diff`), over `harness.mjs`. |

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
   bring `package.json` to them. Compare its root `package.json`'s `overrides` too: ours keep the
   Markdown plugins on the page's KaTeX as Synara's do, since KaTeX's class names change between
   versions (the build refuses to bundle two). npm keeps a nested copy its lockfile already holds:
   drop those entries from `package-lock.json` before `npm install`.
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
| `web/lib/composerImageBlobStore.ts` | Synara's file with one change: an image read back from IndexedDB is copied into memory. In WebKit such a blob is read from its record, and clearing a sent or queued draft deletes the record while its images are still to be uploaded. |
| `web/wsNativeApi.ts` | Since 1.7.5 `lib/serverReactQuery.ts` reads the config and settings a WebSocket welcome carried before asking `server.getConfig` / `server.getSettings`. With no socket Synara's own functions answer null, and so does the shim, so the queries ask the bridge as before. Only the four functions the page imports: the original pulls the whole WebSocket transport into the bundle. |
| `web/hooks/useStartGitHubItemThread.ts` | Synara starts a thread on the pull request; a Cascade session is the app's, so the shim posts `startSession` instead. Same exports. |
| `web/components/githubInbox/GitHubInboxFilterBar.tsx` | Synara's file, two changes. The page lists pull requests alone, and only those that involve the person, so the All / PRs / Issues switch is gone, and how each involves them is picked in the app's own tabs over the page: All, Created, and Assigned, which a review request is too. The bar tells the app how many each lists; its filter menu and removable chips leave that choice out. And it is laid out as the app's own pages are: no title (the toolbar has it), the search first, at the Dashboard's margins; `styles.css` puts the list and the open pull request on the same lines. Same export. |
| `web/components/pullRequest/PullRequestCodeTab.tsx` | The Changes tab is GitHub's own "Files changed" page, which the app shows in a web view under this page. `src/pullRequests/GitHubGap.tsx` leaves the gap, says where it is and what is open over it (`gap`, `src/bridge.ts`), and reads the detail again when the tab is left. With the app's web pages signed out of GitHub (`gitHubPages`) it is Synara's own (`~original`), the diff from `gh`. Same exports. |
| `web/components/pullRequest/PullRequestSummaryTab.tsx` | Synara's module (`~original`), one export changed: `PullRequestPageSummary` is GitHub's own Conversation page, in the same gap, and Synara's own signed out. |
| `web/components/pullRequest/PullRequestMarkdown.tsx` | Synara's (`~original`), given each picture as a link: this page has no network to load one with, nor the sign-in a private repository's needs. Same export. |
| `web/components/pullRequest/PullRequestCommentComposer.tsx` | Synara's (`~original`), whose unsent text outlives it (`src/pullRequests/drafts.ts`): the box goes when GitHub's page takes its place. Same exports. |
| `web/components/pullRequest/GitHubItemPageLayout.tsx` | Synara's module (`~original`), four exports changed. `GitHubItemDetailPage` shows GitHub's page under the title the list knows while the detail is read, and signed out puts the offer to sign in over Synara's tabs; a comment begun in Synara's box is offered over GitHub's page. `PullRequestDetailSkeleton` is GitHub's page too, while the Changes tab's code is fetched. `GitHubItemPageBody` gives the tab to GitHub's page, under the title and without the card of reviewers, checks and labels. `GitHubItemTabs` leaves Timeline out and turns to the tab the app names (`tab`). |
| `web/components/githubInbox/githubInbox.logic.ts` | Synara's module (`~original`), two exports changed: since the app's tab is no filter of the page's, it is not counted among the active ones, so an empty tab offers no "Clear filters" on its account, and clearing them leaves it. |
| `web/components/device/useDeviceVideoStream.ts` | Restores frame dimensions when the Simulator tab reopens so touches land. Retries missing keyframes after 0.5 s with backoff up to 4 s so a still Simulator recovers after a lost frame. Remote capture keeps the socket and decoder active and paints frames even when WebKit hides the document. Keep the remote capture behavior when upstream fixes the first two issues. Same exports. |
| `web/components/mates/matesNav.ts` | The way to the page of one of Synara's mates (its long-lived assistants) from a mention of it. Cascade has none: it goes nowhere. Same exports. |
| `contracts/model.ts` | Synara's file with three changes. Opus 4.5 is not listed, and Opus 4.7 and 4.6 have no fast mode, since Claude Code offers neither (Synara still does); and Claude's 400k auto-compact window is not offered, since the engine does not set it. Same exports. |
| `npm/@tanstack/react-router` | No router: one thread per page. `useParams` answers the page's thread (toasts scope by it), `useSearch` answers no search, the history goes nowhere (a push to `/settings` is told to the app as `openSettings`). |

`tsconfig.json` resolves `~/…` to `src/shims/web/…` first, then the vendored tree (and
`@synara/contracts/…`, with the contracts' own relative imports, to `src/shims/contracts/…`), as the build
does, so a shimmed module type-checks against its shim (a shimmed original is not vendored, unless its shim takes it from `~original/…`).

**Interface language.** Synara ships only its English catalogue, so the pages draw English with no shim.

Build-level adaptations (no file changed): `import.meta.env.*` is defined (production, no
WebSocket URL); `new URL("./x.worker.ts", import.meta.url)` is emitted as `x.worker.js` beside
the page, as Vite does; KaTeX's fonts are `data:` URLs; an npm package Synara patches (`patchedDependencies`: `@pierre/diffs`) is bundled from a patched copy under `.build/`, `node_modules` left as npm
installed it, and the build stops if a patch does not fit the installed version; the theme's font stacks are system fonts
(SF Pro, SF Mono) instead of Inter/Geist/JetBrains Mono from Google Fonts.

Everything else Synara does when its desktop bridge is absent (audio levels, diagnostics, the
desktop window material) it already does on its own: those modules run unchanged.

## Bridge protocol

A page posts to `webkit.messageHandlers.chat` and native calls functions on `window.nativeChat`; `src/bridge.ts` has every
event, push and request of each page. (The Changes page has a bridge of its own, below.)

```ts
{ kind: "request", id: string, method: string, params: object }   // page → native: an RPC, answered by reply()
{ kind: "event", name: string, payload: object }                    // page → native: fire-and-forget

window.nativeChat.reply(id, { ok: true, result } | { ok: false, error: { message, code? } })
window.nativeChat.push(channel, payload)
```

A request id is `"<token>-<n>"`, the token random per page load, so a reply meant for an earlier load cannot settle a request
of this one. A request the app leaves unanswered rejects in the page with `{ code: "timeout" }`, and a later reply is ignored.
Every page sends `ready` when it is up, and again after a reload; the app then pushes its `context`. A page never navigates: a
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

## The Pull Requests page

`PullRequestsPage.html` (`src/pullRequests/main.tsx`, same build and scheme; its CSP also lets images
come from `https://avatars.githubusercontent.com`) is Synara's code review page, `GitHubInbox` and all it
opens (list, filters, detail, checks, comments, diff, merge box), vendored unedited. Cascade shows pull
requests only: the app returns no issues, `styles.css` hides the Pull requests / Issues switch, and
`main.tsx` renames the page through Synara's own catalogue keys. `PullRequestsViewModel` hosts it.

- `"context"` `{ appearance, surface?, locale, active, projects: [{ id, name, cwd }] }`: the projects with
  a repository become Synara's projects. `active` is whether someone is looking at the page; Synara's
  queries read only while it is.
- `"pullRequests"`: `{ kind: "look" }` (someone is looking: read the list again), `{ kind: "synced" }` (the
  backend synced: read it again without starting a sync) and `{ kind: "show", involvement, projectId? }`
  (an Overview total) and `{ kind: "involve", involvement }` (one of the app's tabs), and `{ kind: "tab", tab }` (a link
  in GitHub's page to the pull request's other tab). `src/pullRequests/reading.ts` carries which one a read is for as the list
  request's `look`; see "a look" in AGENTS.md.
- Requests `githubInbox.list` and `pullRequests.detail/diff/action/comment/editTitle/setPinned`, with
  Synara's input and result, go as they are to `POST /api/pull-requests/rpc`
  (`crates/cascade-backend/src/pull_requests.rs`). `diff` and `comment` are asked for only
  signed out of GitHub's web pages.
- Event `startSession` `{ action, projectId, url, title, prompt? }`, from the shim of
  `web/hooks/useStartGitHubItemThread.ts`: Send to agent, Fix findings and Resolve conflicts go to a
  Cascade session, where Synara starts a thread.
- Event `gap` `{ tab, url, x, y, width, height, covered }`: where an open pull request's tab is, which GitHub's
  page fills from under this one; `{}` once left. Event `signIn` `{}`: the person asks to sign in; the
  context's `gitHubPages` turns true and GitHub's page asks in the tab. Event `list` `{ width }`: the list's column, whose top is left
  for the app's tabs.
- Events `involvement` `{ involvement }` and `involvementCounts` `{ everything, authored, assigned }`: All,
  Created and Assigned are the app's own tabs (`PullRequestsView`, the Dashboard's `PillTabs`), over the
  page, which keeps the choice and counts each. The open pull request's tabs are Synara's picker, drawn
  the same in `styles.css`, its thumb sliding by CSS anchor positioning.

Its diff worker is imported as `?worker`, Vite's way; `build.mjs` emits it as `diffs.worker.js`. The diff
is `gh pr diff` without Synara's `--patch`, which gives one patch per commit and so lists a file once for
each commit that touched it. Not ported: Synara's fallback to the local checkout for a diff over 300 files, which GitHub refuses.
`test/pull-requests.test.mjs` covers the page.

## The Changes page

`DiffPage.html` (`src/diff`) is the app's working changes and each commit's patch, which Synara draws in
its `DiffPanel`. That panel is a git client of its own (commit, push, branches, blame), so the page takes
only what draws a file: `@pierre/diffs`, `FileDiffSurface`, `FileDiffHeader`, `DiffWorkerPoolProvider` and
`lib/diffRendering`'s styling. `FileDiffCard` passes the library no annotations, so `FileCard` in
`src/diff/main.tsx` repeats its options and adds the Discard buttons and the links from a line number.
On a newer Synara, compare the two.

It keeps the interface our own page had, apart from the bridge above: `window.nativeDiff` (`render`,
`reveal`, `setTheme`, `setFont`), and `{ type }` messages to the `diff` handler (`ready`, `files`,
`open`, `discard`).
