// A chat stored with a bare Claude alias (`opus`, Synara's default) runs the model the person's
// CLI lists under it, not the newest one Synara's table names: an account the newest Opus has not
// reached must not be sent to it (src/claudeAliases.ts).
import assert from "node:assert/strict";
import { after, before, test } from "node:test";

import { context, fixture, loadPage, providers, typeInComposer, unload, waitFor } from "./harness.mjs";

let page;
const thread = structuredClone(fixture.done.thread);
thread.modelSelection = { provider: "claudeAgent", model: "opus" };
const snapshot = { snapshotSequence: 500, thread };
const status = () => document.querySelector("[data-chat-composer-status-row]")?.textContent ?? "";

before(async () => {
  page = await loadPage();
  page.answerWith("orchestration.getThreadDetailSnapshot", () => snapshot);
  // The thread is on screen before the CLI has answered, as when a chat is opened at launch.
  page.hold("provider.listModels");
  page.push("context", context);
  page.push("providers", providers);
  page.push("thread", { kind: "snapshot", snapshot });
  await waitFor(() => document.querySelector("[data-chat-composer-form] [contenteditable]"), "the composer");
  await waitFor(() => page.held.length > 0, "the model list's request");
});
after(async () => {
  await new Promise((resolve) => setTimeout(resolve, 200));
  await unload();
});

test("a stored alias is named and sent as the model the CLI lists under it", async () => {
  page.hold("provider.listModels", false);
  for (const { id, params } of page.held.splice(0)) {
    const models = params.provider === "claudeAgent"
      ? [{ slug: "claude-opus-5-5", name: "Opus 5.5", alias: "opus" }, { slug: "claude-sonnet-5-5", name: "Sonnet 5.5", alias: "sonnet" }]
      : [];
    page.reply(id, { ok: true, result: { models } });
  }
  await waitFor(() => /Opus 5\.5/.test(status()), "the model the CLI runs for opus", 4_000);
  await typeInComposer("hello");
  const send = await waitFor(() => {
    const button = document.querySelector('button[aria-label="Send message"]');
    return button && !button.disabled ? button : null;
  }, "the send button");
  send.click();
  const turn = await waitFor(
    () => page.requests.find((m) => m.method === "orchestration.dispatchCommand" && m.params?.command?.type === "thread.turn.start"),
    "the turn",
  );
  assert.equal(turn.params.command.modelSelection.model, "claude-opus-5-5");
});
