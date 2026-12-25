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
  // A configured decoder turns each chunk into a frame of the device's pixel size.
  globalThis.VideoDecoder = class {
    static isConfigSupported = async () => ({ supported: true });
    constructor(init) {
      this.state = "unconfigured";
      this.decodeQueueSize = 0;
      this.output = init?.output;
    }
    configure() {
      this.state = "configured";
    }
    decode() {
      this.output?.({ displayWidth: 1206, displayHeight: 2622, close() {} });
    }
    close() {
      this.state = "closed";
    }
  };
  globalThis.EncodedVideoChunk = class {};
  // Synara's frame socket: what the page opens and sends, a socket a test can drive.
  globalThis.WebSocket = class {
    static OPEN = 1;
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


// Synara's frame envelope (packages/shared/src/frameTransport.ts), written by hand.
function frame(sequence, { keyframe = false, codecConfig = false, payload }) {
  const id = new TextEncoder().encode(UDID);
  const bytes = new Uint8Array(17 + id.byteLength + payload.byteLength);
  const view = new DataView(bytes.buffer);
  view.setUint16(0, 0x5346, true);
  view.setUint8(2, 1);
  view.setUint8(3, (keyframe ? 1 : 0) | (codecConfig ? 2 : 0));
  view.setUint32(4, sequence, true);
  view.setFloat64(8, sequence * 16, true);
  view.setUint8(16, id.byteLength);
  bytes.set(id, 17);
  bytes.set(payload, 17 + id.byteLength);
  return bytes.buffer;
}
// An SPS (baseline, level 3.1) as the helper sends before a keyframe, then the keyframe.
const SPS = new Uint8Array([0, 0, 0, 1, 0x67, 0x42, 0xc0, 0x1f, 0xaa]);
const IDR = new Uint8Array([0, 0, 0, 1, 0x65, 0x88, 0x84]);

async function stream(socket, from) {
  socket.fire("open");
  socket.fire("message", { data: frame(from, { codecConfig: true, payload: SPS }) });
  socket.fire("message", { data: frame(from + 1, { keyframe: true, payload: IDR }) });
  const canvas = await waitFor(() => document.querySelector("canvas:not(.invisible)"), "a streaming canvas");
  // happy-dom lays nothing out and captures no pointer.
  Object.defineProperty(canvas, "clientWidth", { configurable: true, value: 402 });
  Object.defineProperty(canvas, "clientHeight", { configurable: true, value: 874 });
  canvas.setPointerCapture = () => {};
  canvas.hasPointerCapture = () => false;
  canvas.releasePointerCapture = () => {};
  return canvas;
}

function press(canvas) {
  const init = { bubbles: true, button: 0, pointerId: 1, offsetX: 201, offsetY: 437 };
  canvas.dispatchEvent(new window.PointerEvent("pointerdown", init));
  canvas.dispatchEvent(new window.PointerEvent("pointerup", init));
}

const touches = (socket) =>
  socket.sent.map((data) => JSON.parse(data)).filter((message) => message.type === "device.frame.touch");

test("a touch still lands after the tab is hidden and shown again", async () => {
  const context = {
    threadId: OWNER, appearance: "dark", locale: "en-US",
    frameSocket: { origin: "ws://127.0.0.1:4321", token: "t0k" },
  };
  page.push("context", { ...context, visible: true });
  page.push("device", { type: "device.thread-state", state: state(4) });
  const first = await waitFor(() => sockets.at(-1)?.readyState !== 3 && sockets.at(-1), "an open frame socket");
  press(await stream(first, 10));
  await waitFor(() => touches(first).length === 2, "a touch over the first socket");
  assert.deepEqual(touches(first).map((t) => t.phase), ["down", "up"]);

  // Another tab: the stream stops, and the canvas keeps its size.
  page.push("context", { ...context, visible: false });
  await waitFor(() => first.readyState === 3, "the first socket closed");
  page.push("context", { ...context, visible: true });
  const second = await waitFor(() => sockets.at(-1) !== first && sockets.at(-1), "a second frame socket");
  press(await stream(second, 20));
  await waitFor(() => touches(second).length === 2, "a touch over the second socket");
  assert.deepEqual(touches(second).map((t) => t.phase), ["down", "up"]);

  Object.defineProperty(document, "visibilityState", { configurable: true, value: "hidden" });
  document.dispatchEvent(new window.Event("visibilitychange"));
  await waitFor(() => second.readyState === 3, "ordinary background tab stops streaming");
  page.push("context", { ...context, visible: true, remoteCapture: true });
  const remote = await waitFor(() => sockets.at(-1) !== second && sockets.at(-1), "hidden capture reopens the socket");
  press(await stream(remote, 30));
  await waitFor(() => touches(remote).length === 2, "a frame painted in a hidden tab");
  page.push("context", { ...context, visible: true, remoteCapture: false });
  await waitFor(() => remote.readyState === 3, "releasing capture respects local visibility");
  delete document.visibilityState;
  document.dispatchEvent(new window.Event("visibilitychange"));
  await waitFor(() => sockets.at(-1) !== remote && sockets.at(-1).readyState !== 3,
    "returning to the visible local tab reopens its socket");
});

const resyncs = (socket) =>
  socket.sent.map((data) => JSON.parse(data)).filter((message) => message.type === "device.frame.resync");

test("a keyframe asked for within the resync cooldown is asked for again, though the screen went still", async () => {
  const context = {
    threadId: OWNER, appearance: "dark", locale: "en-US",
    frameSocket: { origin: "ws://127.0.0.1:4321", token: "t0k" },
  };
  const previous = sockets.at(-1);
  page.push("context", { ...context, visible: false });
  await waitFor(() => previous.readyState === 3, "the previous socket closed");
  page.push("context", { ...context, visible: true });
  page.push("device", { type: "device.thread-state", state: state(5) });
  const socket = await waitFor(() => sockets.at(-1) !== previous && sockets.at(-1), "a frame socket");
  const asked = Date.now();
  await stream(socket, 30);
  assert.equal(resyncs(socket).length, 1, "the first config asks for a fresh keyframe");
  // A frame was lost right after, and nothing follows: the simulator sends none while it is still.
  // The clock is set back to the first ask, so the cooldown holds however slowly the canvas came.
  const now = Date.now;
  Date.now = () => asked;
  try {
    socket.fire("message", { data: frame(34, { payload: IDR }) });
  } finally {
    Date.now = now;
  }
  assert.equal(resyncs(socket).length, 1, "the ask falls within the cooldown");
  await waitFor(() => resyncs(socket).length === 2, "the keyframe asked for again");
  // It came: nothing more is asked.
  socket.fire("message", { data: frame(35, { codecConfig: true, payload: SPS }) });
  socket.fire("message", { data: frame(36, { keyframe: true, payload: IDR }) });
  await new Promise((resolve) => setTimeout(resolve, 1300));
  assert.equal(resyncs(socket).length, 2);
});

test("a new connection asks again as soon as the first did, whatever the last one waited", async () => {
  const lost = sockets.at(-1);
  const before = resyncs(lost).length;
  // A keyframe that never comes: each ask waits twice as long as the one before it.
  lost.fire("message", { data: frame(40, { payload: IDR }) });
  await waitFor(() => resyncs(lost).length >= before + 3, "three asks over the old socket");
  lost.fire("close");
  const socket = await waitFor(() => sockets.at(-1) !== lost && sockets.at(-1), "a new frame socket");
  socket.fire("open");
  socket.fire("message", { data: frame(50, { codecConfig: true, payload: SPS }) });
  assert.equal(resyncs(socket).length, 1, "the first config asks for a fresh keyframe");
  const asked = Date.now();
  await waitFor(() => resyncs(socket).length === 2, "the keyframe asked for again");
  const waited = Date.now() - asked;
  assert.ok(waited < 1500, `asked again after ${waited} ms`);
});
