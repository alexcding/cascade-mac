# The chat page and Synara

The agent chat (`macos/Resources/ChatPage`, served on `cascade-chat://` with no network) is
[Synara](https://github.com/Emanuele-web04/synara)'s own web client (MIT): its transcript,
approval and question cards, message queue and the logic of its composer, run behind Cascade's native
bridge. The message box itself is drawn by the app, as New Task's is (see "The message box"). The backend (`crates/cascade-chat`) speaks
Synara's data: `OrchestrationThread`, `OrchestrationEvent`, `ClientOrchestrationCommand`. This
page reaches it only through the app.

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
| `src/main.tsx` | Entry: React Query, toasts, theme and type scale, the controller. |
| `src/ChatController.tsx` | A slim ChatView: Synara's hooks and components for one thread, with everything of its composer but the box: drafts, sending, the queue, the `/` and `@` menus' rows. |
| `src/nativeComposer.tsx` | The message box's other half: tells the app what to draw and carries out what is done there (see "The message box"). |
| `src/TurnDiffPanel.tsx` | A slim DiffPanel: the turn and whole-thread checkpoint diffs, drawn over the chat, in DiffPanel's per-thread layout. |
| `src/claudeAliases.ts` | Points Synara's bare Claude aliases (`opus`) at the models the person's CLI lists under them, so a chat stored with one is named and sent as what that account runs. |
| `src/threadStream.ts` | Folds pushed snapshots and events into Synara's store. |
| `src/relatedThreads.ts` | Reads the threads the subagent run cards and a subagent's intro need beside the one on screen (its subagents, or its parent and siblings) into Synara's store. |
| `src/decode.ts` | Decodes pushes with Synara's schemas, as its WebSocket transport does. |
| `src/storage.ts` | In-memory `localStorage` if the origin has none; otherwise the real one, with the composer drafts' key merged on write (`storageMerge.ts`) against what this page last loaded or wrote; `willReload` marks a load, since Synara also reads the key without loading it. |
| `src/draftReload.ts` | Reads the drafts again for each chat the page is shown: writes what is pending first, and revokes the object URLs of the images the read replaces. |
| `src/storageMerge.ts` | Merges a page's whole-state write onto what another page stored since. |
| `src/editorDropPaths.ts` | Reads the paths a folder dragged from an editor's file tree carries (`codefiles`, file:// `text/uri-list`), as Synara's `composerDropPaths.ts` does under its desktop shell only. |
| `src/styles.css` | Synara's `index.css` through Tailwind v4, then Cascade's overrides (system fonts, a transparent ground, the strip kept clear for the message box). |
| `src/pullRequests/` | Entry of the Pull Requests page: Synara's code review page (see "The Pull Requests page"). |
| `build.mjs` | esbuild + Tailwind into `macos/Resources/ChatPage`: the three entries (`ChatPage.*`, `DevicePage.*`, `PullRequestsPage.*`) in one build, sharing chunks. |
| `test/` | DOM smoke test, the page's layout (`layout`, laid out in headless Chrome when it is installed), subagent run cards and the composer's running-agents capsule (`subagents`), the queue's survival across pages (`queue-restore`, which loads fresh pages through `remount.mjs`), the storage merge, file attachment by path (`attach-paths`), inline visuals (`visuals`: a `visual.shown` activity drawn with Synara's components where its reply's fence places it, and its follow-up choice sent), what came by hand from Synara 0cf5ea460 (`ported`: the interface English with another language stored, a new `/goal` sent as a visible goal start, Stop on an idle thread blocked by a provider failure, a folder dragged from an editor's tree mentioned by path, an assistant's inline image drawn from its kept attachment), a stored alias sent as the CLI's own model (`model-alias`), what came by hand from Synara 1.7.5 (`ported-1.7.5`: Resume in an empty composer on an interrupted turn, by click and by Enter, and a background task's row with no Stop), what came by hand from Synara 2.6.0 (`ported-2.6.0`: a question put away and brought back, a message that could not be sent put back whole, a follow-up queued before its turn has begun, a follow-up whose image cannot be saved, a chat left before its turn began, a message whose answer was lost), and the fixture harness (`harness.mjs`, with `indexeddb.mjs` for happy-dom, which has no IndexedDB) (`npm test`, `npm run dev:fixture`). |

## Commands

```bash
npm install
npm run build        # verify vendor hashes, bundle, write macos/Resources/ChatPage
npm test             # build, then the DOM smoke test
npm run typecheck    # src/ against the vendored modules
npm run dev:fixture  # print what the page renders for the recorded thread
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
the model the CLI lists under it), and the merge the page's picker runs over
what the CLI reported (`mergeDynamicModelOptions`), behind one global, `cascadeModelCatalog`. The
app runs it in JavaScriptCore (`Services/Chat/ChatModelCatalog.swift`) so a new chat's form lists
models as the chat's composer does; no page loads it, and it reaches nothing.

`src/transcriptItems.ts` says a chat as the rows Synara's page would draw for it, as JSON, for the native chat view
(`crates/cascade-chat-view`). The page runs it where the app draws the conversation (the context's `nativeTranscript`,
`src/nativeTranscript.tsx`); `src/transcriptRows.ts` is built beside the page too, as `TranscriptRows.js`: a thread snapshot in, those rows out. The store, the work log, the
timeline's rows and their words are Synara's; the drawing files are left out of the build (`undrawn` in `build.mjs`), and
what those drew is said as items here. Check it against `MessagesTimeline.tsx` and `TimelineWorkEntryRow.tsx` after taking
newer code. The iPhone app runs it in JavaScriptCore (`ios/Services/ChatRows.swift`).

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
| `web/components/chat/ChatEmptyStateHero.tsx` | A blank chat is headed by Synara's logo, which in Cascade stands for nothing. The words stay without it; same exports. |
| `web/components/chat/ComposerModelPicker.logic.ts` | The model picker takes ⌘1…⌘9 for its rows while open and labels them so; in Cascade those chords are the sidebar's. No row answers a chord and none is labelled with one; same exports otherwise. |
| `web/lib/composerImageBlobStore.ts` | Synara's file with one change: an image read back from IndexedDB is copied into memory. In WebKit such a blob is read from its record, and clearing a sent or queued draft deletes the record while its images are still to be uploaded. |
| `web/components/chat/InlineVisualFrame.tsx` | Synara's file with two changes, for an HTML visual (below, "Inline visuals"). Synara runs agent HTML only under its desktop shell (`isElectron`), whose main process stops a frame navigating itself; here the app's navigation delegate does that, so the frame is always drawn. And Synara writes the document into its frame as `srcdoc`; WebKit gives a srcdoc frame (as a `data:` or `blob:` one) the page's own content security policy, whose `script-src 'self'` stops every inline script of the visual, so the frame loads the same document (built by Synara's `buildInlineVisualDocument`, its policy first) from `cascade-chat://visual/<id>.html`, handed to the app in a `visualDocument` event. Same export. |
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
| `web/components/canvas/CanvasTurnCard.tsx` | Synara draws a card under a turn that touched one of its design canvases. Cascade has no canvases, so no turn carries one; the card draws nothing, and the canvas editor and its PDF export (`pdf-lib`) stay out of the bundle. Same export. |
| `web/components/settings/accounts/ProviderSignInDialog.tsx` | Synara signs an account in by running the CLI's login in a terminal drawn in this dialog (xterm). The page has no terminal and the app serves no sign-in; a CLI signs in from Cascade's own terminal. The dialog closes as it opens, and xterm stays out of the bundle. Same export. |
| `web/components/canvas/canvasPane.tsx` | `openChatCanvasPane`, with which Synara's `/design` opens the chat's canvas in its right dock. No canvases and no dock here, and the command is not offered: it opens nothing. |
| `web/components/artifacts/ArtifactTurnCard.tsx` | Synara draws a card for an artifact or website an agent published to its account service. Cascade has no such service, so no activity carries one; the card draws nothing, and Synara's account, billing and host clients stay out of the bundle. Same export. |
| `web/components/mates/MatesNoticeRow.tsx`, `web/components/mates/matesNav.ts` | The transcript rows of Synara's mates (its long-lived assistants with a hub of their own), and the way to a mate's page from a mention of it. Cascade has none: the rows draw nothing and the navigation goes nowhere. Same exports. |
| `contracts/model.ts` | Synara's file with three changes. Opus 4.5 is not listed, and Opus 4.7 and 4.6 have no fast mode, since Claude Code offers neither (Synara still does); and Claude's 400k auto-compact window is not offered, since the engine does not set it. Same exports. |
| `npm/@tanstack/react-router` | No router: one thread per page. `useParams` answers the page's thread (toasts scope by it), `useSearch` answers no search, the history goes nowhere (a push to `/settings` is told to the app as `openSettings`). |

`tsconfig.json` resolves `~/…` to `src/shims/web/…` first, then the vendored tree (and
`@synara/contracts/…`, with the contracts' own relative imports, to `src/shims/contracts/…`), as the build
does, so a shimmed module type-checks against its shim (a shimmed original is not vendored, unless its shim takes it from `~original/…`).

**Interface language.** Synara's strings go through its i18n (`~/i18n`, i18next and react-i18next)
and its catalogue keys. Synara ships only its English catalogue, so the page draws
English with no shim. `main.tsx` does not call Synara's `initializeI18n`: it would only set the
document's `lang` to `en` (and set it again on every app-settings write), where the page keeps the
app's `locale` from the context. Dates and times format with Synara's format locale, which is the interface language
(`en`), as Synara does. No language picker is offered.

Build-level adaptations (no file changed): `import.meta.env.*` is defined (production, no
WebSocket URL); `new URL("./x.worker.ts", import.meta.url)` is emitted as `x.worker.js` beside
the page, as Vite does; KaTeX's fonts are `data:` URLs; an npm package Synara patches (`patchedDependencies`: LegendList
and `@pierre/diffs`) is bundled from a patched copy under `.build/`, `node_modules` left as npm
installed it, and the build stops if a patch does not fit the installed version; the theme's font stacks are system fonts
(SF Pro, SF Mono) instead of Inter/Geist/JetBrains Mono from Google Fonts.

Everything else Synara does when its desktop bridge is absent (audio levels, diagnostics, the
desktop window material) it already does on its own: those modules run unchanged.

## Bridge protocol

The page posts to `webkit.messageHandlers.chat` and native calls functions on
`window.nativeChat`. Both directions carry JSON.

### Page → native

```ts
{ kind: "request", id: string, method: string, params: object }   // an RPC, answered by reply()
{ kind: "event", name: string, payload: object }                    // fire-and-forget
```

A request id is `"<token>-<n>"`, the token random per page load, so a reply meant for an
earlier load (before a reload) cannot settle a request of this one. A request the app leaves
unanswered rejects in the page with `{ code: "timeout" }`: after 15 s for
`orchestration.getThreadDetailSnapshot`, 60 s for anything else. A reply that comes later is
ignored, as is a reply to a snapshot read the page has cancelled (`{ code: "cancelled" }`,
when the context switches to another thread). Both codes are the page's own; the app never
sends them.

Events:

| name | payload | |
|---|---|---|
| `ready` | `{}` | The page is up. Push `context`, then `providers`, then the thread's snapshot. Sent again after a reload (content process crash). |
| `openLink` | `{ url }` | An http(s) or mailto link was clicked. The page cancels every link click itself (a markdown link is an `<a target="_blank">`), so it never navigates; a link of another scheme goes nowhere. |
| `openFile` | `{ path, line? }` | A file reference was clicked. `path` is absolute and inside `context.cwd` or `context.homeDir`; the page sends nothing for a file outside them (the app should check too). |
| `revealFile` | `{ path }` | "Show in Finder" on a file reference. Same rule for `path`. |
| `openTurnDiff` | `{ threadId, turnId, filePath? }` | "Edit file" on a file of the page's turn diff (Synara opens its own diff editor there): show Cascade's diff of that file. "Review" and the changed-file rows open the diff in the page instead. |
| `openThread` | `{ threadId }` | Show another chat thread: the one a `/fork`, a message's "Fork from here" or Codex's `/review` just made, a thread link, a row of a subagent run card (a subagent's thread, `subagent:<parent>:<provider thread id>`), or a subagent's intro (its parent). Synara navigates to it; the page shows one thread, so the app is asked to. Never sent for the thread on screen. |
| `openSettings` | `{ path }` | Synara's "Manage providers" link. |
| `copy` | `{ text }` | Put text on the pasteboard. The page routes `navigator.clipboard.writeText` here (Synara's copy buttons), since a custom-scheme page may have no Clipboard API. |
| `visualDocument` | `{ id, html }` | An HTML inline visual's built document, which the app serves at `cascade-chat://visual/<id>.html` for its frame (`ChatPageAssets`). `id` is `<load token>-<n>`; the app keeps the page's latest 64 documents, each at most 1 MiB, and forgets them when the page loads again. Not a chat's: the page host takes it whichever chat is in the page. |
| `error` | `{ message, stack? }` | An uncaught error or rejection. |
| `log` | `{ level, message }` | Diagnostics: an RPC the app does not serve (once per method), a push that did not decode with Synara's schema (once per distinct failure). |

### Native → page

```ts
window.nativeChat.reply(id, { ok: true, result } | { ok: false, error: { message, code? } })
window.nativeChat.push(channel, payload)
window.nativeChat.flush()   // the page is about to close: Synara's stores write what they debounce
```

| channel | payload |
|---|---|
| `context` | `ChatContext` (below). Push before anything else and again whenever it changes; a new `threadId` replaces the conversation. `null` takes the chat off the page, which shows nothing until the next context: the app keeps a page across the chats it shows. |
| `providers` | `ServerProviderStatus[]`, Synara's (`contracts/server.ts`), as its `server.getConfig` carries them: `{ provider, instanceId?, driver?, displayName?, enabled?, status: "ready"\|"warning"\|"error", available, authStatus: "authenticated"\|"unauthenticated"\|"unknown", checkedAt, message?, … }`. The page answers `server.getConfig` from it. |
| `thread` | `OrchestrationThreadStreamItem`: `{ kind: "snapshot", snapshot: { snapshotSequence, thread: OrchestrationThread } }` or `{ kind: "event", event: OrchestrationEvent }`. |
| `files` | `{ paths: string[], images: [{ name, mimeType, dataBase64 }] }`, for the message: each path (absolute, of a file or folder) becomes an `@path` mention, never uploaded; each image goes into Synara's image intake as a pasted one does (prepared, held to `PROVIDER_SEND_TURN_MAX_ATTACHMENTS`, uploaded with the message). Refused whole, with a toast, while a plan question waits. Sent for what the message box takes ("+", a drop or a paste there, pictures copied from another app included, as PNG) and for a drop or paste of Finder files on the page, which the app takes whole so WebKit never delivers it: WebKit would give those `File`s no path. The app sorts each file once, on disk with links resolved (`ChatPagePick`): a regular file of an image type the agents take (PNG, JPEG, GIF, WebP) and at most 32 MB is read and sent as an image; anything else, a folder named like an image included, goes by path (`src/nativeFiles.ts`). A drop or paste with no Finder files (an image dragged from a web page, a screenshot on the clipboard) reaches the page as it is: any `image/*` file is uploaded as Synara does, a file with no path is refused. |
| `terminal` | `TerminalComposerState` (`src/terminalComposer.tsx`), whole each time: what became of the messages sent from a terminal session's transcript. See "A terminal session's composer". |
| `composer` | `{ threadId, type, … }`: something done in the message box. See "The message box". |

```ts
interface ChatContext {
  threadId: string;        // the thread shown
  projectId: string;       // the thread's projectId
  cwd: string;             // workspace root; file references resolve against it
  projectName: string;
  appearance: "light" | "dark";
  locale: string;          // BCP 47
  readOnly: boolean;       // nothing to edit, undo or fork from, and no message box but `terminal`'s
  terminal?: { takesFiles: boolean; placeholder?: string };
  chatFontSizePx?: number; // Synara's chat font size (11–18, default 13)
  nativeScrollButton?: boolean; // the app draws the button back to the latest message (the iPhone's glass one):
                                // the `scrollToEnd` event says when, the `scrollToEnd` channel presses it
  homeDir?: string;
}
```

**Thread stream.** Events carry the thread's `sequence`, contiguous from 1; `snapshotSequence`
is the sequence of the last event the snapshot includes. The page applies a snapshot, then the
events after it in order (Synara's `syncServerThreadDetailHotPath` and
`applyOrchestrationEventsHotPath`, coalesced and batched per 16 ms). An event at or below what
is applied is dropped; an event past a gap is held and the page reads the thread again with
`orchestration.getThreadDetailSnapshot` (at once, then backing off from 0.5 s to 30 s while the
reads come back no newer, or time out). A snapshot older than what is applied is ignored. If no
snapshot arrives within 0.5 s of the context, the page asks for one. A context with another
`threadId` switches the stream as it lands: the snapshot pushed right behind it applies, and
anything applied, held or being read for the old thread is dropped.

## The message box

Every chat's message box is the app's (`Scenes/Chat/ChatPageComposerView.swift`), built of New Task's
pieces. The page keeps all of Synara's composer that is not drawing: `ChatController.tsx` runs its
hooks, and `src/nativeComposer.tsx` turns what they say into what the app draws. No part of Synara's
box is drawn, so a change of its looks upstream reaches nothing here; a change of its logic does.

- **Told to the app** as `composer { threadId, state }`, only the parts that changed: the text, the
  round button and what it does (send, stop, resume, next question), the modes, the attachments, the
  open `/` or `@` menu, the permission modes, the models with the current one's effort, speed, thinking
  and context, and how full the conversation is. `state: null` takes the box away. Beside it,
  `composerThumbnail` (an attached image, small), `composerFocus`, `composerModelPanel` (`/model`, "Change
  model") and `composerKey`: a key the page was given and had no use for, which the text field then does.
  The words are Synara's, English.
- **Told to the page** on the `composer` channel, by `type`: `edit`, `key`, `send`, `stop`, `pick`,
  `permission`, `model`, `remove` and the rest (`src/nativeComposer.tsx` has them all). A key goes
  only where the page may have a meaning for it: Return, and the arrows and Tab while a menu is open or the
  caret is on the text's first or last line.
- **The text is the app's while it is written.** Each `edit` carries a number, and the page's text the
  number of the edit it answers: only an answer to the latest is taken, so a slow page never undoes
  a keystroke. What the page writes itself (a picked command, a restored draft, the box emptied by a
  send) comes the same way.
- A mention reads as `@path` in the text, not as a chip. Effort is picked in the app's model panel, as
  New Task's is. The context popover's lines are Synara's ContextWindowMeter's, Claude's prompt cache
  included; its Compact button is not there (Compact is in the Product menu).
- The box is Liquid Glass over the page's foot, and the page runs the whole height behind it. The app tells
  the page how much the box covers on the `composerHeight` channel (`ChatPageModel.setComposerHeight`), and
  `NativeComposerRoom` keeps that room in the slot Synara's own box had, so Synara's own inset keeps the last
  message clear of it; `styles.css` moves Synara's fade from the box's top edge to the page's foot, so there is
  something behind the glass. The box stands 16 points over the window's foot (`ComposerMetrics.foot`); from
  the box's top edge down the conversation blurs, more the lower it is (`NativeComposerBlur`, stacked backdrop
  blurs), and is faint (its own mask in `styles.css`), so it does not vie with the text on the glass. The queue, approvals and questions are the page's, above the box.

## A terminal session's composer

A terminal session's transcript is `readOnly` with a `terminal` in its context. Its message box is
every chat's, but a message goes to the app to be typed into the terminal's CLI
(`TranscriptChatModel.composerRequest`), so what only an engine's thread has is left out or
replaced (`src/terminalComposer.tsx`):

- `thread.turn.start` carries the text as written (no effort prefix, no pasted-text chips) and the
  attachments `attachments.save` answered with; the app reads nothing else of it. There is no
  queue: a message is typed as it is sent, mid-turn too, and the CLI queues it its own way. The app says on
  `terminal` what is `pending`, drawn as sent until the transcript has it or the CLI is back at its prompt.
- A command that opens a list in the terminal (Codex's `/review`) has it drawn by the app in the
  message box's place (`Scenes/Workspace/AgentMenuPanel.swift`), read from the terminal's rows and picked
  from with its keys (`AgentMenuModel`); the page has no part in it.
- A message that was not sent (Stop, a question up in the terminal, which its Enter would answer, or no agent there to read it) comes back as `returned`; the page puts it ahead of the draft, with its
  images, and answers `terminal.returnedTaken { id }`.
- `/` lists every command `provider.listCommands` gives, `/review` and the others Synara keeps for
  itself included, only where it opens the message; `@` lists the worktree's files. A choice only
  writes text.
- "+" opens the file panel at once. The permission mode is not shown, as the app does not know the
  CLI's; Fork Session has its place. That, the model and its panel, and the ring are the app's alone
  (`ChatPageComposerView.Terminal`): the page is told nothing of them.
- Stop sends `thread.turn.interrupt`, Escape in the terminal. `terminal.dismissError` closes an
  error the app pushed.

## RPC methods the app serves

The names are Synara's WebSocket method names (`WS_METHODS`, `ORCHESTRATION_WS_METHODS` in
`contracts/ws.ts`, `contracts/orchestration.ts`), and the shapes are Synara's contract types,
encoded as JSON (the backend implements exactly this list). Types below are in
`vendor/synara/packages/contracts/src`.

| Method | Params | Result |
|---|---|---|
| `orchestration.getThreadDetailSnapshot` | `{ threadId }` | `OrchestrationThreadDetailSnapshot \| null`: `{ snapshotSequence, thread: OrchestrationThread }` |
| `orchestration.dispatchCommand` | `{ command: ClientOrchestrationCommand }` | `{ sequence }`: the sequence of the last event the command produced |
| `orchestration.getTurnDiff` | `OrchestrationGetTurnDiffInput`: `{ threadId, fromTurnCount, toTurnCount, ignoreWhitespace? }` | `OrchestrationGetTurnDiffResult`: `{ threadId, fromTurnCount, toTurnCount, diff }` (a unified patch; one turn is `toTurnCount - 1 → toTurnCount`) |
| `orchestration.getFullThreadDiff` | `OrchestrationGetFullThreadDiffInput`: `{ threadId, toTurnCount, ignoreWhitespace? }` | the same shape, from turn count 0 ("All turns" in the diff panel) |
| `orchestration.getInlineVisual` | `OrchestrationGetInlineVisualInput`: `{ threadId, visualId }` | `OrchestrationGetInlineVisualResult`: `{ visualId, html }`, the stored source of a visual the thread's agent published (the spec JSON, or the HTML document, per the `visual.shown` activity's `format`). A visual that is gone fails coded `inline-visual-missing`. |
| `orchestration.getShellSnapshot` | `{}` | `OrchestrationShellSnapshot`: `{ snapshotSequence, spaces, projects, threads, updatedAt }`, read after a fork or a review as Synara does. The page applies it only when it lists the thread on screen (a shell snapshot prunes every thread it does not list). |
| `provider.listModels` | `ProviderListModelsInput`: `{ provider, instanceId?, refresh?: "if-stale"\|"now", cwd?, binaryPath?, … }` | `ProviderListModelsResult`: `{ models: ProviderModelDescriptor[], source?, cached?, error? }`; a descriptor is `{ slug, name, description?, supportedReasoningEfforts?: {value,label?}[], defaultReasoningEffort?, supportsFastMode?, supportsThinkingToggle?, supportsAutoMode?, contextWindowOptions?, defaultContextWindow?, optionDescriptors?, … }` |
| `provider.getComposerCapabilities` | `{ provider, instanceId? }` | `ProviderComposerCapabilities`: `{ provider, supportsSkillMentions, supportsSkillDiscovery, supportsNativeSlashCommandDiscovery, supportsPluginMentions, supportsPluginDiscovery, supportsRuntimeModelList, supportsThreadCompaction?, supportsThreadImport? }` |
| `provider.listCommands` | `ProviderListCommandsInput`: `{ provider, instanceId?, cwd, threadId?, forceReload?, … }` | `ProviderListCommandsResult`: `{ commands: { name, description? }[], artifacts?, source?, cached? }` |
| `provider.listSkills` | `ProviderListSkillsInput`: `{ provider, instanceId?, cwd, threadId?, forceReload?, … }` | `ProviderListSkillsResult`: `{ skills: ProviderSkillDescriptor[], source?, cached? }` |
| `provider.listPlugins` | `ProviderListPluginsInput` | `ProviderListPluginsResult` (Codex marketplaces; `{ marketplaces: [] }` when none) |
| `provider.listAgents` | `ProviderListAgentsInput`: `{ provider, instanceId?, cwd?, … }` | `ProviderListAgentsResult`: `{ agents: { name, displayName, description?, model? }[] }` |
| `provider.compactThread` | `ProviderCompactThreadInput` | `void` (Claude's "Compact" in the context meter) |
| `projects.searchEntries` | `ProjectSearchEntriesInput`: `{ cwd, query, limit, kind?: "file"\|"directory" }` | `ProjectSearchEntriesResult`: `{ entries: { path, kind, parentPath? }[], truncated }` (the `@` menu) |
| `projects.readFile` | `ProjectReadFileInput`: `{ cwd, relativePath, maxBytes?, previewGrant? }` | `ProjectReadFileResult`: `{ relativePath, contents, truncated, version, encoding, lineEnding, symlink? }` (file-reference hover previews) |
| `projects.resolveWorkspaceFileReferences` | `{ cwd, relativePaths: string[] }` | `{ relativePaths: (string \| null)[] }` (which markdown file references exist) |
| `attachments.save` | `{ threadId, type: "image"\|"file", name, mimeType, dataBase64 }` | `ChatImageAttachment \| ChatFileAttachment`: `{ type, id, name, mimeType, sizeBytes }`. Cascade's own method, replacing Synara's HTTP upload route; the id goes into `thread.turn.start`'s `message.attachments`. |

Commands the page dispatches through `orchestration.dispatchCommand`: `thread.turn.start` (with
`modelSelection`, `providerOptions?`, `assistantDeliveryMode`, `dispatchMode`, `runtimeMode`,
`interactionMode` and Synara's computer-control fields, which the backend may ignore),
`thread.turn.interrupt`, `thread.approval.respond`, `thread.user-input.respond`,
`thread.runtime-mode.set`, `thread.interaction-mode.set`, `thread.meta.update` (runtime and
model settings carried to the next turn), `thread.message.edit-and-resend` (editing the latest
rollbackable user message), `thread.checkpoint.revert` (`scope: "thread"` to revert to a
message, after Synara's confirm dialog; `scope: "files"` for a changed-files card's Undo, newest
turn first), and what Synara's slash commands send (`useComposerSlashCommands`):
`thread.turn.start`, `thread.fork.create` (`/fork`, a message's "Fork from here"; then
`orchestration.getShellSnapshot` and `openThread`), and for Codex's `/review` `thread.create`
plus a `thread.turn.start` with `reviewTarget` on the new thread (then the same), which the
engine runs as Codex's native `review/start`. The pickers those commands open are ChatView's
(`composerMenuItems` in ChatController.tsx) less what the app cannot carry out: `/fork` offers
only "Fork Into Local", and `/review` only "Review Uncommitted Changes" (the page knows no base
branch).

**Follow-ups during a turn** go Synara's way: in "queue" mode (Synara's default; Cmd-Enter
takes the other) the message is held in the page's queue (`composerDraftStore`, drawn by
`ComposerQueuedHeader` above the composer, with Steer, Edit and Delete) and sent with
`dispatchMode: "queue"` when the turn ends (`useChatQueuedTurns`); "steer" sends it at once.
A follow-up written after a send and before its turn has begun is queued too, as Synara 2.6.0 does.
The queue and the drafts are kept per thread in localStorage, their images as blobs in IndexedDB
that the stored draft names (`composerImageBlobStore`; Synara's `ComposerImageBlobCoordinator`,
mounted in `main.tsx`, brings them back on a new page and deletes what nothing names after an hour).
A follow-up whose images cannot be saved stays in the composer. Every chat page shares one
persistent WebKit data store (`ChatPageHost.dataStore`), so they outlive the page: the page made
when a chat comes back finds its queue and, the thread's turn being over, sends it. Synara holds
its queue while the session is "disconnected" (its server reconnects one); here a stopped session
is a CLI that a send starts again, so the controller drains to it as to an idle one. Two pages
open at once share that localStorage; `storage.ts` merges each page's write of the drafts onto
the other's, so neither drops the other's threads. The app has the page write what it debounces
(`nativeChat.flush`) before it closes it, and before a chat leaves the page; the page also writes
what it still holds before it reads the drafts again for the next chat, and lets go of the images
that reading replaces (`draftReload.ts`).
Synara drains the queues of chats off screen too (`QueuedComposerDrainCoordinator`); the page hears
only the thread on screen, so it does not, and a chat left before its send became a turn is not
handed to that drain (`ChatController.tsx`): its queue goes on once the chat is back.

Cmd-F (Synara's `chat.find` binding) opens Synara's find bar over the transcript
(`ChatThreadFindHost`), and the transcript draws Synara's message trail along its edge.

Answered in the page, never sent: `server.getConfig` (from `providers` and `context`),
`server.getSettings` (no Synara server settings; Synara's defaults and the page's own
localStorage apply), `shell.openExternal` → `openLink`, `shell.openInEditor` → `openFile`,
`shell.showInFolder` → `revealFile`, `contextMenu.show` (Synara's in-page menu),
`dialogs.confirm` (Synara's in-page dialog, `confirmDialogFallback`), `orchestration.subscribeThread` (Synara calls it after answering a
question and when an approval was already answered, for a fresh snapshot: the page reads the
thread on screen again and resolves), `orchestration.unsubscribeThread` (resolves), and every
`on…` subscription (none fires; the thread reaches Synara's store from the `thread` push, not
through `orchestration.onThreadEvent`). Optional members of `NativeApi` the app does not serve
(`dialogs.saveFile`, `projects.onFileChange`, `server.prewarmVoice`, `browser.vault`) read as
absent, so Synara's feature checks see them missing. Any other method rejects with
`{ code: "unavailable" }` and is logged once.

## The device page

`DevicePage.html` (`src/device/main.tsx`, same build, same scheme, same CSP as the chat page except
`connect-src cascade-chat:` so the page may `fetch` its own frame stream and nothing else) renders
Synara's `DevicePanel` unedited, alone in the pane's Simulator tab: `mode="sidebar"`,
`runtimeMode="live"`, `isVisible` from the context's `visible`, `onClosePanel` emitting
`closePanel`. Synara's `useDeviceEventBridge` (vendored) feeds `deviceStateStore` from
`device.onEvent`, which the NativeApi shim subscribes to the `"device"` push. It has the chat page's
appearance (theme, surface, type scale, toasts). `device.*` requests are forwarded
(`DEVICE_FORWARDED` in `shims/web/nativeApi.ts`); the chat page's `FORWARDED` is unchanged.

Native sends (`nativeChat.push`):

- `"context"` `{ threadId, appearance, surface?, locale, visible, remoteCapture? }`. `threadId` is the device owner
  (the session's worktree path) and is DevicePanel's `threadId`.
- `"device"`: one Synara `DeviceEvent` as its server pushes it on `device.event`:
  `{ type: "device.thread-state", state }` or `{ type: "device.open-pane-requested", threadId, udid, reason }`.

The page sends:

- events `ready` (native then pushes `context`; the panel reads the owner's state itself), `openLink { url }`
  (setup links), `closePanel`, and `error`/`log` as the chat page's;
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

## Inline visuals

A chat's agent shows a chart, table, comparison or small interactive view with Synara's
`synara_show_visual` tool, which the backend's agent gateway serves to chat CLIs (not to terminal
agents, whose turns no page shows): `crates/cascade-backend/src/gateway/visuals.rs`, a port of
`apps/server/src/agentGateway/inlineVisualTools.ts` keeping its name, description, limits, ids,
`visual.shown` activity and `synara-visual` fence. The page draws the activity with Synara's own
components, unchanged: `MessagesTimeline` places it where the reply's fence puts it (or above the
reply), `InlineVisualBlocks` and its charts, tables, calculator and choices draw a component spec,
and `InlineVisualFrame` (shimmed, above) runs an HTML one; both read the source through
`orchestration.getInlineVisual` (`inlineVisualQueryOptions`). A choice is the reader's next
message, as ChatView's `onSendVisualChoice` sends it (`ChatController.tsx`), and scrolling over an
HTML visual detaches the transcript's follow as ChatView's `onEmbeddedScrollIntent` does.

An HTML visual runs where Synara's desktop runs it: a frame sandboxed `allow-scripts allow-forms`
(no `allow-same-origin`, so an opaque origin, away from the page, its storage and the bridge),
under Synara's policy for the document (no network, inline code and `data:` media only), with
Synara's bootstrap reporting its size and passing theme changes. What differs is where the
document comes from (the shim's note): the page's policy allows one frame source,
`frame-src cascade-chat://visual`, and keeps `connect-src 'none'`. The app's navigation delegate
(`ChatPageHost.allows`) is Synara's `subframeNavigationGuard`: a frame loads only a registered
visual document (or `about:srcdoc` / `about:blank`), so a visual cannot carry data out in a URL it
sends its frame to; a frame that navigates to its own document again loads it a second time, which
Synara's `onLoad` takes as a navigation and stops the visual.

Synara patches LegendList 3.3.3 (`patches/@legendapp%2Flist@3.3.3.patch`) so that putting rows back
in order moves their containers with `Element.moveBefore`, which keeps an HTML visual's frame
loaded. The build applies the patch (2.6.0's transcript needs the rest of it: a height estimate per
row, the row being read kept in place, a transcript shown without a 100 ms wait), but WebKit has no
`moveBefore` (checked in a WKWebView on macOS 27), where it falls back to `insertBefore`. A frame the list re-inserts gets a new
browsing context and loads its document again from the app, a fresh first load to Synara's
`onLoad`, and the visual's own state (a value typed into it) starts over.

## Known gaps against Synara's ChatView

Left out with ChatView itself: the sidebar, header (and its new-thread button and project
actions; a new chat is the app's), split panes, right dock, terminal drawer,
plan sidebar, git and worktree controls, handoffs (and the blocked-handoff notice), sidechats,
export commands, automations, computer control, voice, pinned messages and notes, goal capsule,
the workflow run capsule, MCP connector mentions, plan follow-ups from the plan card, the
Claude-switch tip, and the composer status row's width-adaptive tiers (it always plans for full
width). The transcript's assistant-selection action (select text to quote it in the composer) is
not wired, nor is Stop on a background command's row: Synara lists those tasks in its
Environment panel and hands the transcript's rows a Stop (`BackgroundTaskStopContext`) only in
chats without one, but it sends `thread.task.stop`, which the engine answers with "Provider task
stop failed" (no adapter carries it out), so the page provides none. Synara's composer
predictions (ghost text), usage-limit capsules and card, delegated-threads capsule, design canvas
and new-chat computer picker read services the app does not have, and are not reached.

From Synara 2.6.0's ChatView, not carried over: the "failed tail turn" notice (it finds the message
by `latestTurn.pendingMessageId`, which the engine never sends; it binds the message to its turn),
`claimFocusAtEnd` (the page takes no focus when a chat opens), `settlePendingComposerTurn`, the
`/design` command, and what belongs to services the app does not have: Mates, hubs, canvases,
artifacts, voice, automations and prewarming a session.

The composer's logic is ChatView's for a started thread; the box is the app's ("The message box"). Above it, the capsule row
(`ComposerCapsuleRow`) and Synara's queue, which a Stop pauses (`holdQueuedComposerTurnsForStop`)
until Resume or a message sent by hand. A failed turn offers Synara's "Continue" and "Change
model", and an interrupted one (the person pressed Stop) turns an empty composer's Send into
Synara 1.7.5's Resume, which Enter also presses. Both send Synara's resume prompt as a turn of its
own, as Synara did before 1.7.5: 1.7.5 asks its server instead (`thread.turn.resume`), which
continues the turn with no chat message, or resends a request that never reached the provider. The
engine has no such command, so the prompt shows as the person's message, and the resend case is
not offered.

Synara 0cf5ea460's right-dock changes (each thread's dock width, the subagents dock's model and
effort per row) are not reached: the page has no right dock. A folder dragged from an editor's
file tree is mentioned by path as Synara's desktop does (`editorDropPaths.ts`; Synara reads those
paths only under its desktop shell, the page runs beside its agent as the desktop does); a drag
that carries file URLs is the app's, as a Finder drop is.

Data the new UI reads that the backend does not send yet, so the page goes without it: a new
`/goal` on an idle thread (Synara sends `thread.meta.update` with `goal` and
`goalStartBehavior: "start-with-message"`, and its server records the goal, a visible
`/goal …` user message `goal:<commandId>` and a queued turn carrying `initialGoalStartedAt`
together; the backend keeps no goal and refuses the command, so the composer keeps the text and
a toast says why); an assistant's inline image
kept as an attachment (`ChatImageAttachment.sourcePath`: an image whose alias matches a markdown
image's path is drawn from `/attachments/<id>`, which the app serves); Stop on an idle thread the
engine quarantined (the footer offers it while the session's `lastError` starts with
`PROVIDER_DELIVERY_BLOCK_SUMMARY`, "Thread is blocked by an earlier provider failure", which the
engine never writes; were it written, that Stop would reach a settled thread and do nothing); turn
headers' stop provenance (`turn.stop-requested` activities with `payload.requestedBy: "user"`; the
page sends `requestedBy` on `thread.turn.interrupt`, which the backend ignores) and their start
time from the checkpoint (`OrchestrationCheckpointSummary.startedAt`); Claude's served speed
(`fast-mode.state` activities); the queue's pause on a usage limit (`account.rate-limited`);
"Fork from here" stopping at its message (`thread.fork.create.throughMessageId`, so it forks the
whole thread); and the recovery cursors (`OrchestrationThreadDetailSnapshot.historyRevisionSequence`,
`OrchestrationEventMetadata.checkpointRuntimeSequence`, `OrchestrationThreadActivity.sequenceSource`).
Also: a running turn's diff in full (Synara's server answers `orchestration.getTurnDiff` for a turn
whose summary is a `provider-diff:` placeholder, `status: "missing"`, from the patch it captured
live; the page asks with the cache scope and `liveSnapshot` DiffPanel uses, and shows what the
backend returns); a Claude subagent's own model on its thread (Synara reports the model of the
subagent's assistant messages as thread metadata; here the child shows the model its launch named,
or its parent's); and the end of every subagent task a stop or a crash leaves open (Synara appends
a `stopped` `task.completed` carrying the launching call; here a card of a session that is
`stopped` reads "Stopped" from the session alone, and an open task of a live session still counts).
Synara 3e72c70's task continuation after a usage limit is not reached either: its setting
(`autoResumeAfterUsageLimits`) is off by default and has no switch in the app, and the composer's
usage-limit recovery banner reads thread state the backend never keeps.

The diff panel is DiffPanel's turn view only (TurnDiffPanel.tsx): no working-tree, staged,
branch or compare-ref scopes, no blame, no file tree, no commit and push, since all of them read
git through methods the app does not serve. A fork to a new worktree is not offered: Synara
sends it with `envMode: "worktree"` and no path and creates the worktree on the first send,
and a chat here has no worktree of its own, so the engine refuses it (a typed `/fork worktree`
ends in Synara's "Could not fork thread" toast with the engine's reason).

**Subagents** go Synara's way: the transcript folds a subagent launch into Synara's
`SubagentRunCard` where the tool call ran (`useChatWorkLog`'s `foldSubagentRunWorkEntries`), fed
through `SubagentRunContext` as ChatView feeds it, and while the newest card with subagents at work
is off screen a floating "N running" chip (`SubagentRunningChip`) brings it back. Above the
composer, ChatView's "N agents running" capsule (`ComposerRunningAgentsCapsule`) counts every agent
still at work across the thread, during the turn and after it (`scanSubagentRunCards`,
`deriveRunningSubagentTasks`, `createRunningChildThreadIdsSelector`, `summarizeRunningAgents`), and
a click scrolls to the newest one's card; while it shows, the chip stays hidden. Liveness follows
the root thread's session: once it is `stopped`, nothing it launched is counted as running. Synara keeps the
subagents' own threads in its store through detail subscriptions; the app pushes only the thread
on screen, so `relatedThreads.ts` reads them with `orchestration.getThreadDetailSnapshot` (and, on a
subagent's page, its parent and siblings), again whenever the thread on screen changes, at most
every 500 ms. A card's row opens the subagent's thread through `openThread`; Stop (and the card's
Stop all) sends `thread.turn.interrupt` for the subagent's thread (`useSubagentRunControls`), which
stops that subagent only; "Run in background" is not offered. A subagent's thread opens read-only
(`readOnly` in the context) under Synara's `SubagentThreadIntro`, which names the parent and leads
back to it: it follows its parent's agent, and messaging a running subagent is not ported.

A read-only page's transcript offers no edit, revert, undo or fork, and the approval and question
panels, the turn diff and find still work. A subagent's thread has no composer, so no queue; a
terminal session's transcript has one ("A terminal session's composer").

A user's image attachments load from the page's own scheme: Synara resolves `/attachments/<id>`
against `location.origin`, which WebKit reports as `cascade-chat://page` for the page (checked
in a real web view by `chatPageResolvesAttachmentURLsOnItsScheme`), and the app answers that
path through `attachments.read`. Other images Synara loads over HTTP (local image previews, generated
images) do not load: the page has no network.
