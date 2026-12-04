// Smoke test of the device page (DevicePage.html): Synara's simulator panel behind the bridge.
// Pushes the context and a device thread state the way the app does, and checks what the panel
// draws, what it asks of the app, and the URL and framing of its frame stream.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";

import { loadPage, text, unload, waitFor } from "./harness.mjs";

const OWNER = "/Users/me/project-worktree";
const UDID = "22222222-2222-2222-2222-222222222222";
const DEVICE = {
  udid: UDID,
  platform: "ios-simulator",
  name: "iPhone Test Pro",
  runtime: "iOS 27.0",
  state: "booted",
  bootSource: "synara",
  geometry: { pointWidth: 402, pointHeight: 874, scale: 3 },
};
const state = (version, attached = UDID) => ({
  threadId: OWNER,
  version,
  attachedDeviceUdid: attached,
  attachPhase: "streaming",
  devices: [DEVICE],
  agentActive: false,
  availability: { kind: "available" },
  lastError: null,
});

const sockets = [];
let page;
before(async () => {
  page = await loadPage({ entry: "DevicePage" });
  page.answerWith("device.getThreadState", () => state(1));
  // Installed after the page's window (which brings its own fetch). WebCodecs does not exist in happy-dom; the panel streams only where it does.
  globalThis.VideoDecoder = class {
    static isConfigSupported = async () => ({ supported: true });
    constructor() {
      this.state = "unconfigured";
    }
    configure() {}
    decode() {}
    close() {}
  };
  globalThis.EncodedVideoChunk = class {};
  // Synara's frame socket: what the page opens and sends, a socket a test can drive.
  globalThis.WebSocket = class {
    constructor(url) {
      this.url = url;
      this.sent = [];
      this.listeners = {};
      this.readyState = 0;
      sockets.push(this);
    }
    addEventListener(type, listener) {
      (this.listeners[type] ??= []).push(listener);
    }
    send(data) {
      this.sent.push(data);
    }
    close() {
      this.readyState = 3;
    }
    fire(type, event = {}) {
      if (type === "open") this.readyState = 1;
      for (const listener of this.listeners[type] ?? []) listener(event);
    }
  };
});
after(async () => {
  await unload();
});

const events = (name) => page.posted.filter((message) => message.kind === "event" && message.name === name);

test("the page announces itself and draws nothing until it has a context", () => {
  assert.equal(events("ready").length, 1);
  assert.equal(text().includes("iPhone Test Pro"), false);
});

test("a context and a device state draw the panel and read the owner's state", async () => {
  page.push("context", {
    threadId: OWNER, appearance: "dark", locale: "en-US", visible: true,
    frameSocket: { origin: "ws://127.0.0.1:4321", token: "t0k" },
  });
  page.push("device", { type: "device.thread-state", state: state(1) });
  await waitFor(() => text().includes("iPhone Test Pro"), "the attached device's name in the picker");
  const read = await waitFor(() => page.requests.find((r) => r.method === "device.getThreadState"), "a getThreadState request");
  assert.deepEqual(read.params, { threadId: OWNER });
  assert.equal(document.documentElement.classList.contains("dark"), true);
});

test("the video is Synara's own frame socket, at the backend's origin with the launch's token", async () => {
  const socket = await waitFor(() => sockets[0], "a frame socket");
  assert.equal(socket.url, `ws://127.0.0.1:4321/ws/device-frames?token=t0k&udid=${UDID}`);
  socket.fire("open");
  // A malformed frame is a decode failure, not a crash: no page error.
  socket.fire("message", { data: new Uint8Array([1, 2, 3]).buffer });
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.equal(events("error").length, 0);
});

test("a newer device push replaces the state; a straggler does not", async () => {
  page.push("device", { type: "device.thread-state", state: { ...state(3), devices: [{ ...DEVICE, name: "iPhone Newer" }] } });
  await waitFor(() => text().includes("iPhone Newer"), "the newer state");
  page.push("device", { type: "device.thread-state", state: state(2) });
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.ok(text().includes("iPhone Newer"));
});

test("the close button emits closePanel", async () => {
  const close = document.querySelector('button[aria-label="Close simulator panel"]');
  assert.ok(close, "a close button");
  close.click();
  await waitFor(() => events("closePanel").length === 1, "a closePanel event");
});

