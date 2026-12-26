// Runs a built page (macos/Resources/ChatPage) in happy-dom with a fake native side, which answers
// the page's RPCs as a test says and pushes what the app would push.
import { GlobalRegistrator } from "@happy-dom/global-registrator";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
export const pageDir = join(here, "../../../Resources/ChatPage");

/** What the fake app answers for each RPC the page makes (method → (params) => result). */
const answers = new Map();
function answer(method, params) {
  if (answers.has(method)) return answers.get(method)(params);
  throw Object.assign(new Error(`not served: ${method}`), { code: "unavailable" });
}

/** Loads the page `entry`. Returns the messages it posted and helpers to drive it. `storage` is what
 *  the page's localStorage holds before it loads. `handlers` are message handlers beside the bridge's,
 *  and `isReady` says when a page that does not post the bridge's `ready` is up. */
export async function loadPage({ entry, storage = {}, handlers = {}, isReady }) {
  GlobalRegistrator.register({ url: `http://localhost/${entry}.html`, width: 900, height: 900 });
  for (const [key, value] of Object.entries(storage)) window.localStorage.setItem(key, value);
  document.body.innerHTML = '<div id="chat"></div>';
  // happy-dom lays nothing out: every box is 0×0, into which a virtual list renders nothing. Give each a row's size.
  const sizeOf = () => ({ width: 800, height: 40 });
  for (const [name, axis] of [["clientHeight", "height"], ["offsetHeight", "height"], ["clientWidth", "width"], ["offsetWidth", "width"]]) {
    Object.defineProperty(window.HTMLElement.prototype, name, { configurable: true, get() { return sizeOf(this)[axis]; } });
  }
  // Nor Web Animations: Base UI's popups wait on getAnimations().
  window.Element.prototype.getAnimations ??= function () {
    return [];
  };
  window.HTMLElement.prototype.getBoundingClientRect = function () {
    const { width, height } = sizeOf(this);
    return { x: 0, y: 0, top: 0, left: 0, right: width, bottom: height, width, height, toJSON() {} };
  };
  // Nor does it ever report a size; a virtual list waits for one before it renders a row.
  globalThis.ResizeObserver = window.ResizeObserver = class {
    constructor(callback) {
      this.callback = callback;
    }
    observe(target) {
      const { width, height } = sizeOf(target);
      const size = [{ inlineSize: width, blockSize: height }];
      const entry = {
        target,
        contentRect: { x: 0, y: 0, top: 0, left: 0, right: width, bottom: height, width, height },
        borderBoxSize: size,
        contentBoxSize: size,
        devicePixelContentBoxSize: size,
      };
      setTimeout(() => this.callback([entry], this), 0);
    }
    unobserve() {}
    disconnect() {}
  };
  // A scroll moves nothing and tells no one; a list waits for its first scroll to land.
  const scrollTops = new WeakMap();
  Object.defineProperty(window.HTMLElement.prototype, "scrollTop", {
    configurable: true,
    get() {
      return scrollTops.get(this) ?? 0;
    },
    set(value) {
      scrollTops.set(this, Math.max(0, Number(value) || 0));
    },
  });
  window.HTMLElement.prototype.scrollTo = function (x, y) {
    const top = typeof x === "object" && x !== null ? x.top : y;
    if (top !== undefined) this.scrollTop = top;
    setTimeout(() => this.dispatchEvent(new window.Event("scroll")), 0);
  };
  window.HTMLElement.prototype.scroll = window.HTMLElement.prototype.scrollTo;
  const posted = [];
  const requests = [];
  // Methods the fake app leaves unanswered, and the requests it is sitting on.
  const holding = new Set();
  const held = [];
  window.webkit = {
    messageHandlers: {
      ...handlers,
      chat: {
        postMessage(message) {
          posted.push(message);
          if (message.kind !== "request") return;
          requests.push(message);
          if (holding.has(message.method)) {
            held.push(message);
            return;
          }
          queueMicrotask(() => {
            try {
              window.nativeChat.reply(message.id, { ok: true, result: answer(message.method, message.params) });
            } catch (error) {
              window.nativeChat.reply(message.id, { ok: false, error: { message: error.message, code: error.code } });
            }
          });
        },
      },
    },
  };
  // The bundle installs window.nativeChat and posts `ready` on load.
  await import(pathToFileURL(join(pageDir, `${entry}.js`)).href);
  await waitFor(isReady ?? (() => posted.some((m) => m.kind === "event" && m.name === "ready")), "the page's ready event");
  const push = (channel, payload) => window.nativeChat.push(channel, payload);
  return {
    posted,
    requests,
    push,
    held,
    /** Answers `method` with `result(params)` from now on; undefined, and it is not served. */
    answerWith(method, result) {
      if (result) answers.set(method, result);
      else answers.delete(method);
    },
    /** Leaves `method` unanswered from now on (true) or answers it again (false). */
    hold(method, on = true) {
      if (on) holding.add(method);
      else holding.delete(method);
    },
    reply: (id, reply) => window.nativeChat.reply(id, reply),
  };
}

export async function waitFor(condition, what, timeoutMs = 10_000) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const value = condition();
    if (value) return value;
    if (Date.now() > deadline) throw new Error(`Timed out waiting for ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
}

export function text() {
  return document.getElementById("chat")?.textContent ?? "";
}

export async function unload() {
  // React's scheduler may still hold a commit (it runs on setImmediate); let it run against the
  // window it was scheduled for, rather than one already torn down.
  for (let turn = 0; turn < 3; turn += 1) {
    await new Promise((resolve) => setImmediate(resolve));
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  await GlobalRegistrator.unregister();
}
