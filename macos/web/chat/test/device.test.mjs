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

const fetches = [];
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
  // The frame stream: a body that delivers a record cut across two chunks, then stays open.
  const bad = new Uint8Array([3, 0, 0, 0, 1, 2, 3]);
  globalThis.fetch = (url, init) => {
    fetches.push({ url, init });
    const chunks = [bad.slice(0, 2), bad.slice(2)];
    return Promise.resolve({
      ok: true,
      body: {
        getReader: () => ({
          read: () =>
            chunks.length
              ? Promise.resolve({ done: false, value: chunks.shift() })
              : new Promise((resolve) => init.signal.addEventListener("abort", () => resolve({ done: true }))),
        }),
      },
    });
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
  page.push("context", { threadId: OWNER, appearance: "dark", locale: "en-US", visible: true });
  page.push("device", { type: "device.thread-state", state: state(1) });
  await waitFor(() => text().includes("iPhone Test Pro"), "the attached device's name in the picker");
  const read = await waitFor(() => page.requests.find((r) => r.method === "device.getThreadState"), "a getThreadState request");
  assert.deepEqual(read.params, { threadId: OWNER });
  assert.equal(document.documentElement.classList.contains("dark"), true);
});

test("the frame stream is a fetch of the app's scheme, and its records are read across chunks", async () => {
  const opened = await waitFor(() => fetches[0], "a frame stream fetch");
  assert.match(opened.url, new RegExp(`^cascade-chat://page/device-frames/${UDID}\\?stream=[^&]+$`));
  assert.ok(opened.init.signal instanceof AbortSignal);
  // The malformed record (split in two chunks) is a decode failure, not a crash: no page error.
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

// The helper's real parameter sets (an SPS with no VUI, then the PPS), as the frame socket sends them.
test("each SPS is told no frame is reordered, so WebKit shows every frame as it is decoded", async () => {
  const { withLowLatencySps } = await import("../src/shims/web/lib/lowLatencySps.ts");
  const hex = (bytes) => Buffer.from(bytes).toString("hex");
  const config = Uint8Array.from(Buffer.from("000000012742002aab405c064c800000000128ce3c80", "hex"));
  const rewritten = withLowLatencySps(config);
  assert.equal(
    hex(rewritten),
    "000000012742002aab405c064d00f08846a00000000128ce3c80",
    "the SPS keeps its fields and gains a VUI with bitstream restrictions; the PPS is as it was",
  );
  assert.equal(hex(withLowLatencySps(rewritten)), hex(rewritten), "an SPS that has a VUI is left alone");
  const slice = Uint8Array.from([0, 0, 0, 1, 0x65, 0x88, 0x84, 0x00]);
  assert.equal(withLowLatencySps(slice), slice, "a payload with no SPS is passed on as it is");
  assert.equal(withLowLatencySps(new Uint8Array([0, 0, 1, 0x27, 0x42])).length, 5, "a truncated SPS is left alone");
});
