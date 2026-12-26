// Shim of apps/web/src/nativeApi.ts.
//
// Synara's client reaches its server through one NativeApi object (a WebSocket RPC client, or
// Electron's preload). Here that object is built over Cascade's native bridge: every call
// Synara's code makes lands in one of three places.
//
//  - Forwarded: the methods in DEVICE_FORWARDED and PULL_REQUESTS_FORWARDED become an RPC
//    `{ method: "<group>.<name>", params }` that the app answers from its backend. The names are
//    Synara's own WebSocket method names, so the backend serves the same contract Synara's server does.
//  - Answered here: what the page knows without asking, and what is a native action rather than
//    data (links, the context menu).
//  - Unavailable: anything else rejects with a BridgeError coded "unavailable", logged once
//    to the app. Synara's code treats it as a failed request (a query in error, no data).
import {
  ServerConfig,
  type ContextMenuItem,
  type NativeApi,
} from "@synara/contracts";
import { Schema } from "effect";

import { showConfirmDialogFallback } from "~/confirmDialogFallback";
import { showContextMenuFallback } from "~/contextMenuFallback";

import { BridgeError, emit, logOnce, onPush, request } from "../../bridge";
import { isLook } from "../../pullRequests/reading";

/** The device page's requests: Synara's DEVICE_WS_METHODS, answered by the backend's device layer. */
const DEVICE_FORWARDED = new Set([
  "device.list",
  "device.boot",
  "device.shutdown",
  "device.attach",
  "device.detach",
  "device.getThreadState",
  "device.tap",
  "device.swipe",
  "device.typeText",
  "device.keyEvent",
  "device.pressButton",
  "device.screenshot",
  "device.startRecording",
  "device.stopRecording",
  "device.describeUi",
]);

/** The Pull Requests page's requests, answered by the backend's pull_requests.rs. */
const PULL_REQUESTS_FORWARDED = new Set([
  "pullRequests.detail",
  "pullRequests.diff",
  "pullRequests.action",
  "pullRequests.comment",
  "pullRequests.editTitle",
  "pullRequests.setPinned",
]);

/** The reasons Synara's PullRequestsUnavailableError gives, each with a screen of its own. */
const PULL_REQUESTS_UNAVAILABLE = new Set(["gh-not-installed", "gh-not-authenticated", "rate-limited"]);

/** Asks the app, turning a failure of `gh` itself into the tagged error Synara's page explains. */
async function requestPullRequests(method: string, params: unknown): Promise<unknown> {
  try {
    return await request(method, params);
  } catch (error) {
    if (error instanceof BridgeError && error.code && PULL_REQUESTS_UNAVAILABLE.has(error.code)) {
      throw Object.assign(new Error(error.message), { _tag: "PullRequestsUnavailableError", reason: error.code });
    }
    throw error;
  }
}

/**
 * Optional members of Synara's NativeApi (`name?:` in contracts/ipc.ts) that the app does not
 * serve. They read as absent, as on a Synara host without them, so feature checks
 * (`if (api.projects.onFileChange)`) take the path for their absence instead of calling a
 * method that only rejects.
 */
const ABSENT_OPTIONAL = new Set([
  "dialogs.saveFile",
  "projects.onFileChange",
  "server.prewarmVoice",
  "browser.vault",
  "orchestration.settleTurnDispatch",
  "orchestration.supportsSidechatSourceTranscript",
]);

function unavailable(method: string): Promise<never> {
  logOnce(`unavailable:${method}`, `The page called ${method}, which Cascade does not serve.`);
  return Promise.reject(new BridgeError(`${method} is not available in Cascade.`, "unavailable"));
}

function serverConfig(): ServerConfig {
  const config = {
    cwd: "/",
    worktreesDir: "/",
    keybindingsConfigPath: "/.keybindings.json",
    keybindings: [],
    issues: [],
    providers: [],
    availableEditors: [],
  };
  try {
    return Schema.decodeUnknownSync(ServerConfig)(config);
  } catch {
    return config as unknown as ServerConfig;
  }
}

type Handler = (...args: never[]) => unknown;

const LOCAL: Record<string, Handler> = {
  "server.getConfig": async () => serverConfig(),
  "shell.openExternal": async (url: string) => {
    if (!/^(https?:\/\/|mailto:)/i.test(url)) throw new Error("Only web and mail links can be opened.");
    emit("openLink", { url });
  },
  "contextMenu.show": <T extends string>(items: readonly ContextMenuItem<T>[], position?: { x: number; y: number }) =>
    showContextMenuFallback(items, position),
  // The app keeps no Synara server settings: the page runs on Synara's defaults and the
  // settings it keeps itself (localStorage), as Synara's client does before its server answers.
  "server.getSettings": () => Promise.reject(new BridgeError("No server settings in Cascade.", "unavailable")),
  // Synara's own in-page dialog, as its web build shows it (wsNativeApi.ts): a WKWebView answers
  // window.confirm only if its UI delegate implements the panel, so the page draws its own.
  "dialogs.confirm": (message: string) => showConfirmDialogFallback(message),
  "dialogs.pickFolder": async () => null,
  "githubInbox.list": (input: object) => requestPullRequests("githubInbox.list", { ...input, look: isLook() }),
  // Synara's `device.event` channel arrives as the "device" push (DeviceEvent as is). The device
  // page's useDeviceEventBridge feeds it to deviceStateStore, as it does over Synara's socket.
  "device.onEvent": (listener: (event: unknown) => void) => onPush("device", listener),
};

function methodOf(group: string, name: string): Handler | undefined {
  const method = `${group}.${name}`;
  if (LOCAL[method]) return LOCAL[method];
  // Subscriptions: `onX(callback)` hands back an unsubscribe; none of them fires.
  if (/^on[A-Z]/.test(name)) return () => () => undefined;
  if (PULL_REQUESTS_FORWARDED.has(method)) return (params: unknown = {}) => requestPullRequests(method, params ?? {});
  if (DEVICE_FORWARDED.has(method)) return (params: unknown = {}) => request(method, params ?? {});
  return () => unavailable(method);
}

const groups = new Map<string, unknown>();
function group(name: string): unknown {
  let value = groups.get(name);
  if (!value) {
    const methods = new Map<string, Handler>();
    value = new Proxy(
      {},
      {
        get(_target, property) {
          if (typeof property !== "string" || property === "then") return undefined;
          if (ABSENT_OPTIONAL.has(`${name}.${property}`)) return undefined;
          let method = methods.get(property);
          if (!method) methods.set(property, (method = methodOf(name, property) as Handler));
          return method;
        },
      },
    );
    groups.set(name, value);
  }
  return value;
}

const api = new Proxy(
  {},
  {
    get(_target, property) {
      if (typeof property !== "string" || property === "then") return undefined;
      return group(property);
    },
  },
) as NativeApi;

export function readNativeApi(): NativeApi | undefined {
  return typeof window === "undefined" ? undefined : api;
}

export function ensureNativeApi(): NativeApi {
  return api;
}

export function readNativeApiServerCapability(_capability: string): boolean {
  return false;
}

export function onNativeApiServerCapabilitiesChange(
  listener: () => void,
  options?: { readonly replayCurrent?: boolean },
): () => void {
  if (options?.replayCurrent) listener();
  return () => undefined;
}
