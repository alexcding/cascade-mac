// The conversation drawn by the app under the page (nativeTranscript.tsx): with the context's `nativeTranscript` the page
// says what the conversation is and where, draws none of it itself, and does what the reader did in the app's drawing.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { after, before, test } from "node:test";

import { context, fixture, loadPage, unload, waitFor } from "./harness.mjs";

// happy-dom keeps an observer's callback by a weak reference alone, so one it was given is gone at the next collection.
const held = [];
globalThis.WeakRef = class extends WeakRef {
  constructor(value) {
    super(value);
    held.push(value);
  }
};

let page;
let sequence = 100;
const events = (name) => page.posted.filter((event) => event.kind === "event" && event.name === name).map((event) => event.payload);
const items = () => events("transcript").reduce((all, told) => [...all.slice(0, told.keep), ...JSON.parse(told.items)], []);
const show = (more = {}, thread = fixture.done.thread) => {
  page.push("context", { ...context, nativeTranscript: true, ...more });
  page.push("thread", { kind: "snapshot", snapshot: { snapshotSequence: (sequence += 5), thread } });
};
before(async () => {
  page = await loadPage();
  show();
  page.push("providers", []);
  await waitFor(() => items().length > 0, "the conversation");
});
after(async () => {
  await new Promise((resolve) => setTimeout(resolve, 200));
  await unload();
});

test("the app is told the conversation, and the page draws none of it", () => {
  assert.ok(items().some((item) => item.kind === "user"));
  assert.ok(items().some((item) => item.kind === "text"));
  assert.ok(document.querySelector("[data-native-transcript]"));
  assert.equal(document.querySelector("[data-timeline-row-id], [data-message-id]"), null);
});

test("a row opened in the app's drawing comes back opened", async () => {
  const row = items().find((item) => item.toggle && !item.open);
  assert.ok(row, "the fixture has a row that opens");
  page.push("transcript", { kind: "toggle", key: row.toggle });
  await waitFor(() => items().find((item) => item.toggle === row.toggle)?.open === true, "the row opened");
});

test("text cut in the middle of an emoji is still read", async () => {
  const thread = structuredClone(fixture.done.thread);
  thread.messages.find((message) => message.role === "user").text = "Whole \u{1f600}, half \ud83d";
  show({}, thread);
  await waitFor(() => items().some((item) => item.text === "Whole \u{1f600}, half \ufffd"), "the message");
  assert.ok(events("transcript").every((told) => !told.items.includes("\\ud83d")));
  show();
});

test("a link goes out, and a file goes to the app's editor", async () => {
  page.push("transcript", { kind: "link", url: "https://example.com/a" });
  await waitFor(() => events("openLink").some((each) => each.url === "https://example.com/a"), "the link");
  page.push("transcript", { kind: "link", url: `${context.cwd}/src/a.ts` });
  await waitFor(() => events("openFile").some((each) => each.path === `${context.cwd}/src/a.ts`), "the file");
});

test("away from the end the button to go back shows, and tells the app", async () => {
  const button = () => document.querySelector('[data-native-transcript] button[aria-hidden="false"]');
  assert.equal(button(), null);
  page.push("transcript", { kind: "atEnd", atEnd: false });
  await waitFor(button, "the button");
  button().click();
  assert.equal(events("transcriptEnd").length, 1);
});

test("a notice of the page's keeps the pointer", async () => {
  const over = () => events("transcriptPlace").at(-1).over.length;
  const before = over();
  const viewport = await waitFor(() => document.querySelector('[data-slot="toast-viewport"]'), "the notices' place");
  const notice = viewport.appendChild(document.createElement("div"));
  notice.getBoundingClientRect = () => ({ x: 200, y: 50, width: 300, height: 60 });
  await waitFor(() => over() === before + 1, "the notice is told");
  notice.remove();
  await waitFor(() => over() === before, "and its going");
});

test("a turn's changed files open its changes", async () => {
  const card = items().find((item) => item.kind === "files");
  assert.ok(card, "the fixture's turn changed a file");
  const [says, key] = card.review;
  assert.equal(says, "View changes");
  page.push("transcript", { kind: "toggle", key: `${key}:${card.files[0].path}` });
  await waitFor(() => events("transcriptPlace").at(-1).covered, "the changes over the conversation");
});

for (const [what, change] of [
  ["a turn that failed", (thread) => {
    const { turnId } = thread.latestTurn;
    thread.latestTurn.state = "error";
    thread.activities = [...thread.activities.filter((each) => each.kind !== "turn.completed"),
      { id: "failed", kind: "runtime.error", tone: "error", summary: "Runtime error", turnId, sequence: 9_999, createdAt: thread.latestTurn.completedAt, payload: { message: "Overloaded" } }];
  }],
  ["a chat forked from another", (thread) => { thread.forkSourceThreadId = "another"; }],
]) {
  test(`${what} is the page's to draw`, async () => {
    show();
    await waitFor(() => document.querySelector("[data-native-transcript]"), "the app's drawing");
    const thread = structuredClone(fixture.done.thread);
    change(thread);
    show({}, thread);
    await waitFor(() => !document.querySelector("[data-native-transcript]"), "the page's own timeline");
  });
}

test("a chat whose agent ran a subagent is the page's to draw", async () => {
  const thread = JSON.parse(readFileSync(new URL("fixtures/claude-subagent.json", import.meta.url), "utf8")).parentRunning;
  show({ threadId: thread.id, projectId: thread.projectId }, thread);
  await waitFor(() => document.querySelector('[data-testid="subagent-run-card"]'), "its card");
  assert.equal(document.querySelector("[data-native-transcript]"), null);
  show();
  await waitFor(() => document.querySelector("[data-native-transcript]"), "the app's drawing again");
});

test("a chat with a picture is the page's to draw", async () => {
  const thread = structuredClone(fixture.done.thread);
  thread.messages.find((message) => message.role === "user").attachments = [{ type: "image", id: "a", name: "a.png", mimeType: "image/png", sizeBytes: 8 }];
  show({}, thread);
  await waitFor(() => !document.querySelector("[data-native-transcript]"), "the page's own timeline");
  assert.deepEqual(events("transcriptPlace").at(-1), {});
});

test("without it the page draws the conversation, and says nothing of it", async () => {
  const before = events("transcript").length;
  show({ nativeTranscript: undefined });
  await waitFor(() => !document.querySelector("[data-native-transcript]"), "the page's own timeline");
  assert.equal(events("transcript").length, before);
});
