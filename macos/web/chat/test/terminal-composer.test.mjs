// The composer of a terminal session's transcript (terminalComposer.tsx): the page is read-only and
// still sends, what it sends is typed into the terminal by the app, and what the app says of it on
// "terminal" is drawn around the composer.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";

import { composer, context, editComposer, fixture, loadPage, menuRows, tellComposer, text, typeInComposer, unload, waitFor } from "./harness.mjs";

const terminal = { takesFiles: true };
const quiet = {};
let page;
let sequence = 100;
before(async () => {
  page = await loadPage();
  page.answerWith("provider.getComposerCapabilities", () => ({
    provider: "claudeAgent",
    supportsSkillMentions: false,
    supportsSkillDiscovery: false,
    supportsNativeSlashCommandDiscovery: true,
    supportsPluginMentions: false,
    supportsPluginDiscovery: false,
    supportsRuntimeModelList: false,
  }));
  page.answerWith("provider.listCommands", () => ({
    commands: [{ name: "review", description: "Review a pull request" }, { name: "compact" }, { name: "model" }],
  }));
  page.answerWith("terminal.returnedTaken", () => null);
  page.answerWith("terminal.dismissError", () => null);
  page.answerWith("attachments.save", (params) => ({ type: "image", id: "saved-1", name: params.name, mimeType: params.mimeType, sizeBytes: 8 }));
  page.push("context", { ...context, readOnly: true, terminal });
  page.push("terminal", quiet);
  page.push("providers", []);
  page.push("thread", { kind: "snapshot", snapshot: { snapshotSequence: (sequence += 5), thread: fixture.done.thread } });
  await waitFor(composer, "the composer");
});
after(async () => {
  await new Promise((resolve) => setTimeout(resolve, 200));
  await unload();
});

const written = () => composer().text.value;
const picture = () => composer().attachments.find((each) => each.kind === "image" && each.label === "shot.png");
const asked = (method) => page.requests.filter((message) => message.method === method);
const starts = () =>
  asked("orchestration.dispatchCommand").filter((message) => message.params.command.type === "thread.turn.start");
const submit = () =>
  document.querySelector("[data-chat-composer-form]").dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
const button = (label) =>
  [...document.querySelectorAll("[data-chat-composer-slot] button")].find(
    (each) => each.textContent.trim() === label || each.getAttribute("aria-label") === label,
  );

test("the box leaves the agent to the app, and offers no permission mode, edit or revert", () => {
  const { permission, model, context: meter, extras, takesFiles } = composer();
  assert.deepEqual({ permission, model, meter, extras, takesFiles }, { permission: null, model: null, meter: null, extras: [], takesFiles: true });
  assert.equal(document.querySelector('[aria-label*="Revert" i], [aria-label*="Edit message" i]'), null);
});

test("a message goes as written, and shows until the transcript has it", async () => {
  await typeInComposer("fix the tests");
  await waitFor(() => written().includes("fix the tests"), "the text");
  submit();
  const sent = await waitFor(() => starts()[0], "the message");
  assert.equal(sent.params.command.message.text, "fix the tests");
  assert.deepEqual(sent.params.command.message.attachments, []);
  await waitFor(() => !written().includes("fix the tests"), "the composer to empty");
  page.push("terminal", { ...quiet, pending: ["fix the tests"] });
  await waitFor(() => text().includes("fix the tests"), "its bubble");
  page.push("terminal", { ...quiet, pending: ["fix the tests", "then the docs"] });
  await waitFor(() => /fix the tests[^]*then the docs/.test(text()), "both, in order");
  page.push("terminal", quiet);
  await waitFor(() => !text().includes("fix the tests"), "the bubble to go");
});

test("a slash lists the CLI's own commands, those Synara keeps for itself too, and inserts one", async () => {
  await typeInComposer("/rev");
  const item = await waitFor(() => menuRows().find((row) => row.name === "review"), "the command");
  tellComposer({ type: "pick", id: item.id });
  await waitFor(() => /^\/?review\s*$/i.test(written().trim()), "the command in the message");
  submit();
  const sent = await waitFor(() => starts()[1], "the command to be sent");
  assert.equal(sent.params.command.message.text.trim(), "/review");
  assert.equal(asked("orchestration.dispatchCommand").some((message) => /review/.test(message.params.command.type)), false);
});

test("one message goes behind another, and one that comes back goes into the composer with its image", async () => {
  page.push("files", { paths: [], images: [{ name: "shot.png", mimeType: "image/png", dataBase64: "iVBORw0KGgo=" }] });
  await waitFor(picture, "the image");
  await typeInComposer("look at this");
  await waitFor(() => written().includes("look at this"), "the text");
  submit();
  const sent = await waitFor(() => starts()[2], "the message");
  assert.equal(sent.params.command.message.attachments[0].id, "saved-1");
  page.push("terminal", { ...quiet, pending: ["look at this"] });
  await typeInComposer("next");
  submit();
  await waitFor(() => starts().length === 4, "the next goes too: the CLI queues it");
  await typeInComposer("later");
  page.push("terminal", {
    ...quiet,
    returned: {
      id: "r1",
      text: "look at this",
      files: [
        { id: "saved-1", name: "shot.png", path: "/tmp/shot.png" },
        { id: "gone", name: "a b.png", path: "/tmp/a b.png" },
      ],
    },
  });
  await waitFor(() => asked("terminal.returnedTaken").length === 1, "the acknowledgement");
  assert.equal(asked("terminal.returnedTaken")[0].params.id, "r1");
  await waitFor(() => /look at this.*later/s.test(written()), "both messages");
  assert.ok(picture(), "its image");
  page.push("terminal", quiet);
});

test("an agent at work can be stopped, and takes a message all the same", async () => {
  const { thread } = fixture.done;
  const at = new Date().toISOString();
  const running = {
    ...thread,
    updatedAt: at,
    latestTurn: { ...thread.latestTurn, turnId: "turn-live", completedAt: null, state: "running" },
    session: { ...thread.session, status: "running", activeTurnId: "turn-live", updatedAt: at },
  };
  editComposer("");
  const image = picture();
  if (image) tellComposer({ type: "remove", kind: "image", id: image.id });
  page.push("thread", { kind: "snapshot", snapshot: { snapshotSequence: (sequence += 5), thread: running } });
  await waitFor(() => composer().action?.kind === "stop", "Stop");
  editComposer("and this");
  await waitFor(() => composer().action?.kind === "send" && composer().action.enabled, "Send");
});

test("Return sends a message that ends in a path outside the worktree", async () => {
  const before = starts().length;
  editComposer("look at @/etc/hosts");
  await waitFor(() => written() === "look at @/etc/hosts", "the text");
  tellComposer({ type: "key", key: "Enter" });
  await waitFor(() => starts().length === before + 1, "the message");
  assert.equal(starts().at(-1).params.command.message.text, "look at @/etc/hosts");
});

test("Codex's /review is written as any command is, with none of Synara's review picker", async () => {
  const thread = { ...fixture.done.thread, modelSelection: { provider: "codex", instanceId: "codex", model: "gpt-5.5" }, session: null };
  page.push("thread", { kind: "snapshot", snapshot: { snapshotSequence: (sequence += 5), thread } });
  editComposer("/rev");
  const item = await waitFor(() => menuRows().find((row) => row.name === "review" && row.id.includes("codex")), "Codex's command");
  tellComposer({ type: "pick", id: item.id });
  await waitFor(() => /^\/?review\s*$/i.test(written().trim()) && menuRows().length === 0, "the command in the message, its menu closed");
});

test("nothing failed", () => {
  assert.deepEqual(page.posted.filter((message) => message.kind === "event" && message.name === "error"), []);
});
