// What the page took from Synara 2.6.0 (5f6ef8784) beyond the vendored files: the parts of
// ChatView that ChatController.tsx ports by hand.
//
//   a question can be put away to read the chat behind it, and brought back, read-only or not
//   a message that could not be sent goes back into the composer whole, its images too
//   a follow-up to a turn that was sent and has not begun is queued, not refused
//   a queued follow-up being sent shows once: as its message, not in the queue too
//   a chat left before its turn began sends its queue once it is back
//   a message the engine took, whose answer was lost, is not put back to be sent twice
//   images that cannot be saved with a queued follow-up leave the draft where it is
//   WebKit's ResizeObserver notice, which a Mermaid diagram sets off, is no error
// A queued image that comes back on a fresh page is queue-restore.test.mjs's.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";

import { composer, context, fixture, loadPage, providers, typeInComposer, unload, waitFor } from "./harness.mjs";
import { failWrites } from "./indexeddb.mjs";

const DRAFTS_KEY = "synara:composer-drafts:v1";
const idle = fixture.done.thread;
let page;
let sequence = 100;
/** The thread as the last push left it: what a test sends goes on from there. */
let shown;
before(async () => {
  page = await loadPage();
  page.push("context", context);
  page.push("providers", providers);
  push(idle);
  await waitFor(composer, "the composer");
});
after(async () => {
  await new Promise((resolve) => setTimeout(resolve, 200));
  await unload();
});

function push(thread) {
  sequence += 5;
  shown = thread;
  page.push("thread", { kind: "snapshot", snapshot: { snapshotSequence: sequence, thread } });
}
const later = (ms = 0) => new Promise((resolve) => setTimeout(resolve, ms));
const written = () => composer()?.text.value ?? "";
const inTurnBox = () => /Ask for follow-up changes/.test(composer()?.placeholder ?? "");
const slot = () => document.querySelector("[data-chat-composer-slot]");
const capsule = () => document.querySelector('[data-testid="composer-pending-question-capsule"]');
const turnStarts = () =>
  page.requests.filter((m) => m.method === "orchestration.dispatchCommand" && m.params?.command?.type === "thread.turn.start");
const submit = () =>
  document.querySelector("[data-chat-composer-form]").dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
const image = (name) => ({ name, mimeType: "image/png", dataBase64: Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]).toString("base64") });
function draft() {
  window.nativeChat.flush();
  return JSON.parse(window.localStorage.getItem(DRAFTS_KEY) ?? "{}").state?.draftsByThreadId?.[context.threadId] ?? {};
}
const now = () => new Date().toISOString();

/** `base` with `turnId` running. */
function running(base, turnId) {
  const at = now();
  return {
    ...base,
    updatedAt: at,
    latestTurn: { ...base.latestTurn, turnId, assistantMessageId: null, requestedAt: at, startedAt: at, completedAt: null, state: "running" },
    session: { ...base.session, status: "running", activeTurnId: turnId, updatedAt: at },
  };
}
/** `base` with the message `command` sent. */
function withSent(base, command) {
  const at = now();
  const user = base.messages.find((message) => message.role === "user");
  return {
    ...base,
    updatedAt: at,
    messages: [...base.messages, { ...user, id: command.message.messageId, text: command.message.text, turnId: null, createdAt: at, updatedAt: at }],
  };
}
/** `base`, whose turn was running, with it over. */
function over(base) {
  const at = now();
  return {
    ...base,
    updatedAt: at,
    latestTurn: { ...base.latestTurn, completedAt: at, state: "completed" },
    session: { ...base.session, status: "ready", activeTurnId: null, updatedAt: at },
  };
}

function asking() {
  const { thread } = fixture.atApproval;
  const approval = thread.activities.find((activity) => activity.kind === "approval.requested");
  const asked = {
    ...approval,
    id: "activity-question-hide",
    kind: "user-input.requested",
    summary: "User input requested",
    tone: "info",
    payload: {
      requestId: "question-hide",
      questions: [{ id: "q", header: "Pick", question: "Which colour should it be?", options: [{ label: "Red", description: "a" }, { label: "Blue", description: "b" }] }],
    },
  };
  return { ...thread, updatedAt: now(), activities: [...thread.activities.filter((activity) => activity !== approval), asked] };
}

test("late dictation cannot become an answer to a new question", async () => {
  const inputContext = composer().inputContext;
  assert.equal(inputContext, "");
  push(asking());
  await waitFor(() => composer()?.inputContext?.includes("question-hide"), "the answer field");
  const before = page.requests.length;
  page.push("composer", { threadId: context.threadId, type: "edit", inputContext, text: "late", cursor: 4, seq: 1, collapsed: true });
  page.push("composer", { threadId: context.threadId, type: "send", inputContext });
  await later(50);
  assert.equal(written(), "");
  assert.ok(!page.requests.slice(before).some((r) => r.params?.command?.type === "thread.user-input.respond"));
  push(idle);
  await waitFor(() => composer()?.inputContext === "", "ordinary draft");
});

for (const readOnly of [false, true]) {
  test(`a question is put away and brought back${readOnly ? " on a read-only page" : ""}`, async () => {
    page.push("context", { ...context, readOnly });
    push(asking());
    const option = () => [...(slot()?.querySelectorAll("button") ?? [])].find((button) => /Blue/.test(button.textContent ?? ""));
    await waitFor(option, "the question's options");
    assert.equal(capsule(), null);
    const hide = await waitFor(() => slot().querySelector('button[aria-label="Hide question"]'), "the button that hides it");
    hide.click();
    const waiting = await waitFor(capsule, "the question's capsule");
    assert.match(waiting.textContent, /Which colour should it be\?/);
    assert.equal(option(), undefined, "its options are put away");
    waiting.click();
    await waitFor(option, "the options again");
    assert.equal(capsule(), null);
    page.push("context", context);
    push(idle);
    await waitFor(() => composer() && !option(), "the composer without the question");
  });
}

test("a message that could not be sent goes back into the composer with its image", async () => {
  page.answerWith("attachments.save", () => {
    throw new Error("The disk is full.");
  });
  page.push("files", { paths: [], images: [image("shot.png")] });
  await waitFor(() => draft().attachments?.length === 1, "the attached image");
  await typeInComposer("Look at this.");
  const before = turnStarts().length;
  submit();
  await waitFor(() => /The disk is full\./.test(document.body.textContent ?? ""), "the error");
  await waitFor(() => written().includes("Look at this."), "the text back");
  await waitFor(() => draft().attachments?.map((a) => a.name).join() === "shot.png", "the image back");
  assert.equal(turnStarts().length, before, "nothing was sent");
  assert.equal(composer().attachments.filter((each) => each.kind === "image").length, 1, "the image is shown once");

  page.answerWith("attachments.save", ({ type, name, mimeType }) => ({ type, id: `saved-${name}`, name, mimeType, sizeBytes: 8 }));
  submit();
  const sent = await waitFor(() => turnStarts()[before], "the message sent again");
  assert.equal(sent.params.command.message.text, "Look at this.");
  assert.deepEqual(sent.params.command.message.attachments.map((a) => a.name), ["shot.png"]);
  push(over(running(withSent(shown, sent.params.command), "turn-a")));
  await waitFor(() => (draft().attachments ?? []).length === 0, "the draft let go");
});

test("a follow-up to a turn that has not begun is queued, then sent once, shown once", async () => {
  const before = turnStarts().length;
  await typeInComposer("Start on it.");
  await later(50);
  submit();
  const first = (await waitFor(() => turnStarts()[before], "the first message")).params.command;
  // The engine has the message; its turn has not begun.
  const started = withSent(shown, first);
  push(started);
  await later(100);
  await typeInComposer("And then the tests.");
  await later(50);
  submit();
  await waitFor(() => draft().queuedTurns?.some((turn) => turn.prompt === "And then the tests."), "the queued follow-up");
  await waitFor(() => !written().includes("And then the tests."), "the composer to let it go");
  assert.match(slot().textContent, /And then the tests\./, "it shows over the composer");
  assert.equal(turnStarts().length, before + 1, "held, not sent");
  assert.doesNotMatch(document.body.textContent ?? "", /still being sent/i);

  const inTurn = running(started, "turn-b");
  push(inTurn);
  await later(100);
  assert.equal(turnStarts().length, before + 1, "held while the turn runs");
  // Its send is left unanswered, so the moment it is on its way can be looked at.
  page.hold("orchestration.dispatchCommand");
  push(over(inTurn));
  const second = (await waitFor(() => turnStarts()[before + 1], "the queued follow-up sent")).params.command;
  assert.equal(second.message.text, "And then the tests.");
  const timesDrawn = () => (document.getElementById("chat").textContent.match(/And then the tests\./g) ?? []).length;
  await waitFor(() => timesDrawn() === 1, "it drawn once");
  assert.doesNotMatch(slot().textContent, /And then the tests\./, "and not in the queue");
  page.hold("orchestration.dispatchCommand", false);
  for (const message of page.held.splice(0)) page.reply(message.id, { ok: true, result: { sequence: 1 } });
  push(over(running(withSent(over(inTurn), second), "turn-c")));
  await later(100);
  assert.equal(turnStarts().length, before + 2, "sent once");
});

test("a chat left before its turn begins still sends its queue once it is back", async () => {
  const before = turnStarts().length;
  const here = shown;
  await typeInComposer("Begin.");
  await later(50);
  submit();
  const first = (await waitFor(() => turnStarts()[before], "the message")).params.command;
  // Another chat, before the engine has said anything of this one's turn.
  page.push("context", { ...context, threadId: "another-chat" });
  push({ ...idle, id: "another-chat" });
  await later(100);
  page.push("context", context);
  const inTurn = running(withSent(here, first), "turn-away");
  push(inTurn);
  await waitFor(inTurnBox, "the running composer");
  await typeInComposer("Then this.");
  await later(50);
  submit();
  await waitFor(() => draft().queuedTurns?.length === 1, "the queued follow-up");
  push(over(inTurn));
  const second = (await waitFor(() => turnStarts()[before + 1], "the queued follow-up sent")).params.command;
  assert.equal(second.message.text, "Then this.");
  push(over(running(withSent(over(inTurn), second), "turn-back")));
  await later(100);
  assert.equal(turnStarts().length, before + 2, "sent once");
});

test("a message the engine took is not put back when its answer is lost", async () => {
  const before = turnStarts().length;
  const here = shown;
  page.hold("orchestration.dispatchCommand");
  await typeInComposer("Take this.");
  await later(50);
  submit();
  const sent = (await waitFor(() => turnStarts()[before], "the message")).params.command;
  push(withSent(here, sent));
  await later(100);
  page.hold("orchestration.dispatchCommand", false);
  for (const message of page.held.splice(0)) page.reply(message.id, { ok: false, error: { message: "No answer came." } });
  await later(200);
  assert.doesNotMatch(written(), /Take this\./, "it is in the transcript already");
  push(over(running(shown, "turn-taken")));
  await later(100);
});

test("a follow-up whose image cannot be saved stays in the composer", async () => {
  push(running(shown, "turn-d"));
  await waitFor(inTurnBox, "the running composer");
  page.push("files", { paths: [], images: [image("late.png")] });
  await waitFor(() => draft().attachments?.length === 1, "the attached image");
  await typeInComposer("With this one.");
  await later(50);
  failWrites.on = true;
  try {
    submit();
    await waitFor(() => /Could not save queued images/.test(document.body.textContent ?? ""), "the error");
  } finally {
    failWrites.on = false;
  }
  assert.match(written(), /With this one\./);
  assert.deepEqual(draft().queuedTurns ?? [], []);
  submit();
  const [queued] = await waitFor(() => (draft().queuedTurns?.length ? draft().queuedTurns : null), "it queued once saving works");
  assert.equal(queued.images.length, 1);
  assert.ok(queued.images[0].blobKey, "the queue names the saved image");
  assert.equal(JSON.stringify(queued).includes("base64"), false, "and does not hold its bytes");
  assert.equal(written().includes("With this one."), false);
});

test("WebKit's ResizeObserver notice is not reported as an error; a real one is", async () => {
  const errors = () => page.posted.filter((m) => m.kind === "event" && m.name === "error");
  const before = errors().length;
  window.dispatchEvent(new window.ErrorEvent("error", { message: "ResizeObserver loop completed with undelivered notifications." }));
  assert.equal(errors().length, before);
  window.dispatchEvent(new window.ErrorEvent("error", { message: "boom", error: new Error("boom") }));
  assert.equal(errors().at(-1)?.payload.message, "boom");
  page.posted.splice(page.posted.indexOf(errors().at(-1)), 1);
});

test("nothing failed: every push matched Synara's contract", () => {
  const failed = (m) => m.name === "error" || (m.name === "log" && /does not match Synara's contract/.test(m.payload?.message ?? ""));
  assert.deepEqual(page.posted.filter((m) => m.kind === "event" && failed(m)).map((m) => m.payload), []);
});
