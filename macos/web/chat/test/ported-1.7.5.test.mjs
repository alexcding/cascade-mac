// What the page took from Synara 1.7.5 (bd36bdd5d) beyond the vendored files: the parts of
// ChatView that ChatController.tsx ports by hand.
//
//   an interrupted turn offers Resume in an empty composer, sent as Synara's continue prompt
//   Enter in that empty composer resumes too, and a draft turns Resume back into Send
//   a running background task's row reports the task and offers no Stop (the engine stops none)
import assert from "node:assert/strict";
import { after, before, test } from "node:test";

import { context, fixture, loadPage, providers, typeInComposer, unload, waitFor } from "./harness.mjs";

let page;
before(async () => {
  page = await loadPage();
  page.push("context", context);
  page.push("providers", providers);
  push(fixture.done.thread);
  await waitFor(() => document.querySelector("[data-chat-composer-form] [contenteditable]"), "the composer");
});
after(async () => {
  await new Promise((resolve) => setTimeout(resolve, 200));
  await unload();
});

let sequence = 100;
function push(thread) {
  sequence += 5;
  page.push("thread", { kind: "snapshot", snapshot: { snapshotSequence: sequence, thread } });
}
const dispatched = (type) =>
  page.requests.filter((message) => message.method === "orchestration.dispatchCommand" && message.params?.command?.type === type);
const resumeButton = () => document.querySelector('button[aria-label="Resume task"]');
const RESUME_PROMPT =
  "Continue the interrupted task from the existing conversation and working state. First verify which operations have already completed; avoid repeating them and resume the remaining work.";

/** The finished fixture thread with its latest turn interrupted (the person pressed Stop). */
function interrupted() {
  const thread = structuredClone(fixture.done.thread);
  thread.latestTurn = { ...thread.latestTurn, state: "interrupted" };
  return thread;
}

/** What the engine answers a resume with: its message, on a turn of its own, stopped again. */
function resumedAndInterrupted(command, n) {
  const thread = interrupted();
  const at = new Date(Date.parse(thread.latestTurn.completedAt) + n * 1000).toISOString();
  const turnId = `turn-resumed-${n}`;
  thread.messages.push({
    ...structuredClone(thread.messages.find((message) => message.role === "user")),
    id: command.message.messageId,
    text: command.message.text,
    turnId,
    createdAt: at,
    updatedAt: at,
  });
  thread.latestTurn = { ...thread.latestTurn, turnId, state: "interrupted", requestedAt: at, startedAt: at, completedAt: at };
  return thread;
}

test("a completed turn offers no Resume", async () => {
  await waitFor(() => document.querySelector('button[aria-label="Send message"]'), "the send button");
  assert.equal(resumeButton(), null);
});

test("an interrupted turn offers Resume in an empty composer and sends Synara's continue prompt", async () => {
  push(interrupted());
  const button = await waitFor(() => {
    const found = resumeButton();
    return found && !found.disabled ? found : null;
  }, "the Resume button");
  const before = dispatched("thread.turn.start").length;
  button.click();
  const request = await waitFor(() => dispatched("thread.turn.start")[before], "the resumed turn");
  const { command } = request.params;
  assert.equal(command.threadId, context.threadId);
  assert.equal(command.message.text, RESUME_PROMPT);
  push(resumedAndInterrupted(command, 1));
});

test("Enter in the empty composer resumes, and a draft turns Resume back into Send", async () => {
  // The resumed turn of the test above was stopped again.
  await waitFor(() => resumeButton(), "the Resume button");
  const before = dispatched("thread.turn.start").length;
  const editor = document.querySelector("[data-chat-composer-form] [contenteditable]");
  editor.focus();
  editor.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  const request = await waitFor(() => dispatched("thread.turn.start")[before], "the turn Enter resumed");
  assert.equal(request.params.command.message.text, RESUME_PROMPT);
  push(resumedAndInterrupted(request.params.command, 2));
  await waitFor(() => resumeButton(), "the Resume button again");
  await typeInComposer("a follow-up");
  await waitFor(() => (resumeButton() === null ? true : null), "Send in place of Resume");
  assert.ok(document.querySelector('button[aria-label="Send message"]'), "the send button");
});

test("a running background task's row offers no Stop: the engine carries out no thread.task.stop", async () => {
  const thread = structuredClone(fixture.done.thread);
  const turnId = thread.latestTurn.turnId;
  const at = thread.latestTurn.startedAt;
  thread.latestTurn = { ...thread.latestTurn, state: "running", completedAt: null };
  thread.session = { ...thread.session, status: "running", activeTurnId: turnId };
  const activity = (id, kind, payload, offset) => ({
    id,
    kind,
    summary: kind,
    tone: kind === "tool.completed" ? "tool" : "info",
    payload,
    turnId,
    sequence: 1000 + offset,
    createdAt: new Date(Date.parse(at) + offset).toISOString(),
  });
  thread.activities = [
    ...thread.activities,
    activity("bg-launch", "tool.completed", {
      itemType: "command_execution",
      status: "completed",
      title: "Command run",
      detail: "Bash: sleep 20 && echo done",
      data: {
        toolCallId: "toolu_bg",
        toolName: "Bash",
        input: { command: "sleep 20 && echo done", description: "Sleep 20 seconds", run_in_background: true },
      },
    }, 1),
    activity("bg-started", "task.started", { taskId: "task-bg", taskType: "local_bash", toolUseId: "toolu_bg", detail: "Sleep 20 seconds" }, 2),
    activity("bg-backgrounded", "task.updated", { taskId: "task-bg", isBackgrounded: true, status: "running" }, 3),
  ];
  push(thread);
  // The turn's tool calls fold into one "1 in background, ran 1 command" summary; open it.
  const group = await waitFor(
    () => [...document.querySelectorAll("button[aria-expanded]")].find((b) => /in background/.test(b.textContent ?? "")) ?? null,
    "the turn's tool summary",
  );
  if (group.getAttribute("aria-expanded") !== "true") group.click();
  const row = await waitFor(() => document.querySelector('[data-background-task="task-bg"]'), "the background task's row");
  assert.equal(row.getAttribute("data-background-task-status"), "running");
  // ChatView supplies Stop only where the engine can stop the task; here the reactor answers the
  // command with "Provider task stop failed", so the row only reports the task.
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.equal([...row.querySelectorAll("button")].find((button) => /Stop/.test(button.textContent ?? "")), undefined);
});

test("nothing failed: every push matched Synara's contract", () => {
  const logs = page.posted.filter((m) => m.kind === "event" && (m.name === "error" || (m.name === "log" && /decode|did not/i.test(m.payload?.message ?? ""))));
  assert.deepEqual(logs, []);
});
