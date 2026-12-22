// A follow-up queued while a turn runs lives in the page's localStorage (Synara's composer
// drafts), and the app's chat pages share one persistent data store: leaving the chat closes its
// page, and the page made when it comes back finds the queue. This queues one in a page, then
// loads fresh pages (each in a process of its own, test/remount.mjs) on what it left.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { after, before, test } from "node:test";

import { savedIndexedDb } from "./indexeddb.mjs";
import { context, fixture, loadPage, providers, typeInComposer, unload, waitFor } from "./harness.mjs";

const DRAFTS_KEY = "synara:composer-drafts:v1";
const FOLLOW_UP = "Queued for after the turn.";
const IMAGE = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]).toString("base64");
const here = dirname(fileURLToPath(import.meta.url));

let page;
before(async () => {
  page = await loadPage();
});
after(async () => {
  await unload();
});

const idle = fixture.done.thread;
const at = new Date().toISOString();
const running = {
  ...idle,
  latestTurn: { ...idle.latestTurn, turnId: "turn-2", assistantMessageId: null, requestedAt: at, startedAt: at, completedAt: null, state: "running" },
  session: { ...idle.session, status: "running", activeTurnId: "turn-2", updatedAt: at },
};

/** A new page on `storage`, shown `thread` under `pageContext`. */
function remount(storage, pageContext, thread, waitMs = 2500) {
  const result = spawnSync(process.execPath, [join(here, "remount.mjs")], {
    input: JSON.stringify({ storage, images, context: pageContext, snapshot: { snapshotSequence: 100, thread }, waitMs }),
    encoding: "utf8",
    timeout: 60_000,
  });
  assert.equal(result.status, 0, result.stderr);
  return JSON.parse(result.stdout);
}

const queued = (storage, threadId) =>
  JSON.parse(storage[DRAFTS_KEY] ?? "{}").state?.draftsByThreadId?.[threadId]?.queuedTurns ?? [];

let left;
let images;

test("a follow-up queued during a running turn is written to the page's storage", async () => {
  page.push("context", context);
  page.push("providers", providers);
  page.push("thread", { kind: "snapshot", snapshot: { snapshotSequence: 50, thread: running } });
  await waitFor(() => /Ask for follow-up changes/.test(document.getElementById("chat")?.textContent ?? ""), "the running composer");
  page.push("files", { paths: [], images: [{ name: "shot.png", mimeType: "image/png", dataBase64: IMAGE }] });
  await waitFor(() => document.querySelector("[data-chat-composer-form] img"), "the attached image");
  await typeInComposer(FOLLOW_UP);
  await new Promise((resolve) => setTimeout(resolve, 50));
  document.querySelector("[data-chat-composer-form]").dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
  // The app has the page write what it holds back before it closes it (ChatPageHost.close).
  const turns = await waitFor(() => {
    window.nativeChat.flush();
    left = { [DRAFTS_KEY]: window.localStorage.getItem(DRAFTS_KEY) };
    const turns = queued(left, context.threadId);
    return turns.length > 0 ? turns : null;
  }, "the queued follow-up in storage");
  assert.equal(turns.length, 1);
  assert.equal(turns[0].prompt, FOLLOW_UP);
  // Its image is kept beside it, in IndexedDB, and named by the queue.
  assert.equal(turns[0].images.length, 1);
  images = await savedIndexedDb();
  assert.ok(JSON.stringify(images).includes(turns[0].images[0].blobKey));
  // Queued, not sent.
  const sent = page.requests.filter((m) => m.params?.command?.type === "thread.turn.start");
  assert.deepEqual(sent, []);
});

test("another chat's page neither sends nor drops the queue", () => {
  const other = { ...idle, id: "thread-two", session: { ...idle.session, threadId: "thread-two" } };
  const result = remount(left, { ...context, threadId: "thread-two" }, other, 1500);
  assert.deepEqual(result.errors, []);
  assert.deepEqual(result.turnStarts, []);
  assert.equal(queued(result.storage, "thread-two").length, 0);
  assert.equal(queued(result.storage, context.threadId)[0]?.prompt, FOLLOW_UP);
  assert.equal(queued(result.storage, context.threadId)[0]?.images.length, 1);
});

for (const [status, why] of [
  ["ready", "its session idle"],
  ["stopped", "its CLI gone, as after a restart"],
]) {
  test(`the chat's page, back on the thread with its turn over and ${why}, sends the queued follow-up`, () => {
    const thread = { ...idle, session: { ...idle.session, status } };
    const result = remount(left, context, thread);
    assert.deepEqual(result.errors, []);
    assert.equal(result.turnStarts.length, 1, JSON.stringify(result.turnStarts));
    const [command] = result.turnStarts;
    assert.equal(command.threadId, context.threadId);
    assert.equal(command.message.text, FOLLOW_UP);
    assert.equal(command.dispatchMode, "queue");
    assert.deepEqual(result.uploads, [{ name: "shot.png", dataBase64: IMAGE }]);
    assert.deepEqual(command.message.attachments.map((attachment) => attachment.id), ["saved-shot.png"]);
    // Sent, it leaves the queue.
    assert.equal(queued(result.storage, context.threadId).length, 0);
  });
}

test("another page's draft is neither dropped nor brought back by this page's writes", async () => {
  // What is stored, past this page's own view of it: where another chat page writes.
  const stored = window.localStorage.inner;
  const read = () => JSON.parse(stored.getItem(DRAFTS_KEY));
  const other = "thread-of-another-page";
  window.nativeChat.flush();
  await typeInComposer("Mine.");
  window.nativeChat.flush();
  const theirs = read();
  theirs.state.draftsByThreadId[other] = { prompt: "Theirs.", attachments: [] };
  stored.setItem(DRAFTS_KEY, JSON.stringify(theirs));

  // Synara reads the drafts to check an attachment was kept; nothing is loaded by it.
  window.localStorage.getItem(DRAFTS_KEY);
  await typeInComposer("Mine, longer.");
  window.nativeChat.flush();
  assert.equal(read().state.draftsByThreadId[other]?.prompt, "Theirs.");
  assert.match(read().state.draftsByThreadId[context.threadId].prompt, /Mine, longer\./);

  // Another chat is shown, so the page loads the drafts, theirs with them; right after, they send it.
  page.push("context", { ...context, threadId: "thread-shown-next" });
  const sent = read();
  delete sent.state.draftsByThreadId[other];
  stored.setItem(DRAFTS_KEY, JSON.stringify(sent));
  await new Promise((resolve) => setTimeout(resolve, 100));
  page.push("context", context);
  page.push("thread", { kind: "snapshot", snapshot: { snapshotSequence: 60, thread: running } });
  await waitFor(() => /Ask for follow-up changes|Mine, longer/.test(document.getElementById("chat")?.textContent ?? ""), "the chat again");
  await typeInComposer("Mine, last.");
  window.nativeChat.flush();
  assert.equal(read().state.draftsByThreadId[other], undefined);
});

test("a chat switch keeps what was just typed, and lets go of the images it loads again", async () => {
  // Held by the page: each URL made for an image and not revoked keeps the image in memory.
  const held = new Set();
  const { createObjectURL, revokeObjectURL } = window.URL;
  const count = (make, revoke) => {
    window.URL.createObjectURL = make;
    window.URL.revokeObjectURL = revoke;
  };
  count(
    (blob) => {
      const url = createObjectURL.call(window.URL, blob);
      held.add(url);
      return url;
    },
    (url) => {
      held.delete(url);
      revokeObjectURL.call(window.URL, url);
    },
  );
  try {
    await typeInComposer(" Just typed.");
    // The queued follow-up's image is in every load. No flush here: the page writes by itself.
    for (let turn = 0; turn < 6; turn += 1) {
      page.push("context", { ...context, threadId: turn % 2 ? context.threadId : "thread-shown-next" });
      await new Promise((resolve) => setTimeout(resolve, 120));
      assert.ok(held.size <= 1, `${held.size} image URLs held after ${turn + 1} switches`);
    }
    await waitFor(() => held.size === 1, "the queued image loaded again");
    window.nativeChat.flush();
    const stored = JSON.parse(window.localStorage.getItem(DRAFTS_KEY)).state.draftsByThreadId[context.threadId];
    assert.match(stored.prompt, /Just typed\./);
    assert.equal(stored.queuedTurns.length, 1);
  } finally {
    count(createObjectURL, revokeObjectURL);
  }
});
