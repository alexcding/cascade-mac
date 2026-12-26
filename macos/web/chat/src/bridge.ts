// A page's only channel to the app: the device page's and the Pull Requests page's (the Changes page has one of
// its own, src/diff/main.tsx). A page has no network; it talks to native through one WebKit message handler and functions native calls on
// window.nativeChat. SYNARA.md documents this protocol; native implements exactly it.
//
// page → native   webkit.messageHandlers.chat.postMessage(message)
//   { kind: "request", id, method, params }   an RPC; native answers with nativeChat.reply
//   { kind: "event", name, payload }          fire-and-forget:
//       ready   {}                           the page is up; push "context"
//       openLink { url }                     an http(s) or mailto link was clicked
//       copy    { text }                     copy to the pasteboard (Synara's copy buttons)
//       error   { message, stack? }          an uncaught error, for the app's log
//       log     { level, message }           diagnostics (an RPC the app does not serve)
//
// The device page (DevicePage.html, src/device/main.tsx) speaks the same protocol with:
//   events  ready {} (native then pushes "context"; the panel reads the owner's state itself)
//           openLink { url }  (the setup checklist's links; http(s) or mailto)
//           closePanel {}     (DevicePanel's onClosePanel: native closes the Simulator tab)
//   push    "context"  DeviceContext { threadId, appearance, surface?, locale, visible, frameSocket? }
//           "device"   one Synara DeviceEvent, as its server pushes on `device.event`:
//                      { type: "device.thread-state", state: ThreadDeviceState } |
//                      { type: "device.open-pane-requested", threadId, udid, reason }
//   requests  device.<name> for Synara's DEVICE_WS_METHODS (list, boot, shutdown, attach, detach,
//                      getThreadState, tap, swipe, typeText, keyEvent, pressButton,
//                      screenshot, startRecording, stopRecording, describeUi): Synara's input as params, its result as the reply;
//   frames    Synara's own frame socket, opened by its vendored `lib/deviceFrameSource.ts`:
//             ws://127.0.0.1:<port>/ws/device-frames?udid=<udid>&token=<token>, the origin and token
//             from the context; video, resyncs and live touches go over it as in Synara.
//
// The Pull Requests page (PullRequestsPage.html, src/pullRequests/main.tsx) speaks it with:
//   events  ready {}, openLink { url }, copy { text }
//           startSession { action: "send"|"findings"|"conflicts", projectId, url, title, prompt? }
//                      Synara's "Send to agent", "Fix findings" and "Resolve conflicts"
//           gap { tab, url, x, y, width, height, covered } an open pull request's tab, "summary" or
//                      "changes": the app shows GitHub's page of it there, under this one; `covered`
//                      while a menu or dialog is open. {} once the tab is left
//           signIn {}  the person asks to sign in to GitHub: `gitHubPages` turns true, and its pages ask
//           list { width } how wide the list's column is, which the app's tabs stand over; 0 while an
//                      open pull request has its place
//           involvement { involvement } the choice the app's tabs show, when it comes up and on a change
//           involvementCounts { everything, authored, assigned } how many each tab lists; {} while unread
//   push    "context"       PullRequestsContext
//           "pullRequests"  PullRequestsNote: { kind: "look" } someone is looking: read the list again;
//                      { kind: "synced" } the backend synced: read it, which must start no sync;
//                      { kind: "show", involvement, projectId? } the list under this filter alone;
//                      { kind: "involve", involvement } one of the app's tabs, the other filters as they are;
//                      { kind: "tab", tab } a link in GitHub's page leads to the pull request's other tab
//   requests  githubInbox.list and pullRequests.<name> (detail, diff, action, comment, editTitle,
//                      setPinned): Synara's input as params, its result as the reply. The list's params also say whether the read is a look (`look`).
//
// RPC methods: Synara's WebSocket method names and contract shapes; the lists the app serves are in
// shims/web/nativeApi.ts, documented in SYNARA.md.
//
// Request ids are "<per-load token>-<n>", unique across reloads of the page. A request the app
// leaves unanswered rejects on its own, coded "timeout" (requestTimeoutMs); a reply that comes
// later is ignored.
//
// native → page
//   nativeChat.reply(id, { ok: true, result } | { ok: false, error: { message, code? } })
//   nativeChat.push(channel, payload)

/** The device page's context push (see src/device/main.tsx). */
export interface DeviceContext {
  /** The device owner (the session's worktree path); the page passes it as DevicePanel's threadId. */
  threadId: string;
  appearance: "light" | "dark";
  surface?: string;
  locale: string;
  /** The host is streaming this tab even if WebKit hides its local document. */
  remoteCapture?: boolean;
  /** DevicePanel streams only while visible to a local or remote viewer. */
  visible: boolean;
  /**
   * Where Synara's frame socket is (`/ws/device-frames`): the backend's loopback origin, and the
   * token that admits a socket for this launch. Absent until the app has asked the backend.
   */
  frameSocket?: { origin: string; token: string };
}

/** The Pull Requests page's context push (see src/pullRequests/main.tsx). */
export interface PullRequestsContext {
  appearance: "light" | "dark";
  surface?: string;
  locale: string;
  /** Someone is looking: the app is in front and the page on screen. The page reads only then. */
  active: boolean;
  /** An open pull request's tabs are GitHub's own pages: the app's web pages are signed in to GitHub, or
   *  the person is signing in there now. Without, they are Synara's own, read through `gh`. */
  gitHubPages?: boolean;
  /** The projects with a GitHub repository. */
  projects: ReadonlyArray<{ id: string; name: string; cwd: string }>;
}

/** The open pull request's tabs, each a page of GitHub's. */
export type PullRequestTab = "summary" | "changes";

export type PullRequestsNote =
  | { kind: "tab"; tab: PullRequestTab }
  | { kind: "look" }
  | { kind: "synced" }
  | { kind: "involve"; involvement: "everything" | "authored" | "assigned" }
  | { kind: "show"; involvement: "authored" | "assigned"; projectId?: string };

type Reply = { ok: true; result: unknown } | { ok: false; error: { message: string; code?: string } };
type PushChannel = "context" | "device" | "pullRequests";

declare global {
  interface Window {
    webkit?: { messageHandlers?: { chat?: { postMessage: (message: unknown) => void } } };
    nativeChat?: {
      reply: (id: string, reply: Reply) => void;
      push: (channel: PushChannel, payload: unknown) => void;
    };
  }
}

export class BridgeError extends Error {
  constructor(
    message: string,
    readonly code?: string,
  ) {
    super(message);
    this.name = "BridgeError";
  }
}

const pending = new Map<
  string,
  { method: string; resolve: (value: unknown) => void; reject: (error: Error) => void }
>();
const listeners = new Map<PushChannel, Set<(payload: unknown) => void>>();
const latest = new Map<PushChannel, unknown>();
let nextId = 1;
/** Tells this load's requests from an earlier load's, whose replies may still be in flight. */
const loadToken = (() => {
  try {
    const bytes = new Uint8Array(6);
    crypto.getRandomValues(bytes);
    return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
  } catch {
    return Math.random().toString(16).slice(2, 14);
  }
})();

/** How long the app has to answer a request before it rejects with code "timeout". */
const DEFAULT_TIMEOUT_MS = 60_000;
/** GitHub may take five minutes over a merge, which the backend waits out. */
const PULL_REQUEST_ACTION_TIMEOUT_MS = 6 * 60_000;
export function requestTimeoutMs(method: string): number {
  // A test shortens every timeout to see one fire.
  const override = (globalThis as { __cascadeChatTest?: { requestTimeoutMs?: number } }).__cascadeChatTest
    ?.requestTimeoutMs;
  if (typeof override === "number" && override > 0) return override;
  return method === "pullRequests.action" ? PULL_REQUEST_ACTION_TIMEOUT_MS : DEFAULT_TIMEOUT_MS;
}

function post(message: unknown): void {
  const handler = window.webkit?.messageHandlers?.chat;
  handler?.postMessage(message);
}

export function request<T = unknown>(method: string, params: unknown = {}): Promise<T> {
  const id = `${loadToken}-${nextId++}`;
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => {
      if (!pending.delete(id)) return;
      logOnce(`timeout:${method}`, `The app did not answer ${method} in time.`);
      reject(new BridgeError(`${method} timed out.`, "timeout"));
    }, requestTimeoutMs(method));
    const settle = () => clearTimeout(timer);
    pending.set(id, {
      method,
      resolve: (value) => {
        settle();
        resolve(value as T);
      },
      reject: (error) => {
        settle();
        reject(error);
      },
    });
    try {
      post({ kind: "request", id, method, params });
    } catch (error) {
      pending.delete(id);
      settle();
      reject(error instanceof Error ? error : new Error(String(error)));
    }
  });
}

export function emit(name: string, payload: Record<string, unknown> = {}): void {
  post({ kind: "event", name, payload });
}

export function onPush<T>(channel: PushChannel, listener: (payload: T) => void): () => void {
  let set = listeners.get(channel);
  if (!set) listeners.set(channel, (set = new Set()));
  set.add(listener as (payload: unknown) => void);
  return () => set.delete(listener as (payload: unknown) => void);
}

export function latestPush<T>(channel: PushChannel): T | undefined {
  return latest.get(channel) as T | undefined;
}

const loggedOnce = new Set<string>();
export function logOnce(key: string, message: string, level: "info" | "warn" = "warn"): void {
  if (loggedOnce.has(key)) return;
  loggedOnce.add(key);
  emit("log", { level, message });
}

window.nativeChat = {
  reply(id, reply) {
    const entry = pending.get(id);
    if (!entry) return;
    pending.delete(id);
    if (reply.ok) entry.resolve(reply.result);
    else entry.reject(new BridgeError(reply.error?.message ?? "Request failed", reply.error?.code));
  },
  push(channel, payload) {
    latest.set(channel, payload);
    for (const listener of listeners.get(channel) ?? []) {
      try {
        listener(payload);
      } catch (error) {
        reportError(error);
      }
    }
  },
};

export function reportError(error: unknown): void {
  const message = error instanceof Error ? error.message : String(error);
  const stack = error instanceof Error ? error.stack : undefined;
  emit("error", { message: message.slice(0, 4000), ...(stack ? { stack: stack.slice(0, 8000) } : {}) });
}

window.addEventListener("error", (event) => {
  // WebKit's notice that a size it watches changed while it was telling of one; it tells the rest
  // in the next frame. Nothing went wrong.
  if (!event.error && /^ResizeObserver loop/.test(event.message)) return;
  reportError(event.error ?? event.message);
});
window.addEventListener("unhandledrejection", (event) => {
  // A request the app does not serve is expected; it is logged once where it is made.
  if (event.reason instanceof BridgeError && event.reason.code === "unavailable") return;
  reportError(event.reason);
});

// Links go to the app. A markdown link is an <a target="_blank">, which a page on the app's
// scheme must not follow (nor open as a window): every anchor click is cancelled before
// anything else sees it, and a web or mail link is handed to the app instead. Other schemes
// are dropped. Handlers of the page's own (file chips, thread links) still run: the event is
// not stopped, only its default.
const OPENABLE_LINK = /^(https?:|mailto:)/i;
function interceptLink(event: MouseEvent): void {
  if (event.type === "auxclick" && event.button !== 1) return;
  const target = event.target as Element | null;
  const anchor = target?.closest?.("a[href]") as HTMLAnchorElement | null;
  if (!anchor) return;
  event.preventDefault();
  const href = anchor.getAttribute("href") ?? "";
  if (OPENABLE_LINK.test(href.trim())) emit("openLink", { url: anchor.href || href.trim() });
}
document.addEventListener("click", interceptLink, true);
document.addEventListener("auxclick", interceptLink, true);

// The app owns the pasteboard: Synara's copy buttons write through the Clipboard API, which a
// page on a custom scheme may not have (not a secure context) or may be refused, so text
// copies go to the app as a `copy` event instead.
try {
  const clipboard = navigator.clipboard ?? ({} as Clipboard);
  Object.defineProperty(clipboard, "writeText", {
    configurable: true,
    value: async (text: string) => emit("copy", { text: String(text) }),
  });
  if (!navigator.clipboard) Object.defineProperty(navigator, "clipboard", { configurable: true, value: clipboard });
} catch {
  // Leave Synara's own fallback (execCommand) in place.
}
