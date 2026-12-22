// The Changes page (DiffPage.html): the working changes behind window.nativeDiff. Hands it what
// the app hands it, and checks what it draws and what it asks of the app.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { after, before, test } from "node:test";

import { parsePatchFiles } from "@pierre/diffs";

import { inGitOrder } from "../src/diff/gitOrder.ts";
import { blocksOf, parseDiff, splitPatch } from "../src/diff/parse.ts";
import { loadPage, text, unload, waitFor } from "./harness.mjs";

const fixture = (name) => readFileSync(new URL(`./fixtures/${name}`, import.meta.url), "utf8");
const patch = fixture("discard-blocks.patch");
/** What the backend discards for each selection, held to the same file (local/patch.rs). */
const expected = JSON.parse(fixture("discard-blocks.json"));
const labels = {
  openFile: "Open File", open: "Open", binary: "Binary file", large: "Diff too large to display.", discard: "Discard",
  discardHelp: "Discard this change block", untracked: "Untracked files", moreUntracked: "More untracked files",
  empty: "No uncommitted changes", emptyCommit: "No changes (empty or merge commit).", moreFiles: "More files (diff truncated)",
};
const snapshot = (more = {}) => ({ diff: patch, untracked: ["Notes.md"], revision: "r1", labels, language: "en", ...more });
const FILES = ["App.swift", "fä.txt", "gone.py", "new name.ts", "new.rs", "pic.bin", "sql.txt", "tail.txt"];

const posts = [];
const sent = (type) => posts.filter((message) => message.type === type);
const discards = () => [...document.querySelectorAll(".cascade-diff-discard")];
const drawn = () => [...document.querySelectorAll("[data-file-index]")].map((element) => element.dataset.diffFilePath);

// The test browser runs no workers: the highlighter's never answers, and the lines stay plain.
globalThis.Worker = class extends EventTarget {
  postMessage() {}
  terminate() {}
};

before(() =>
  loadPage({ entry: "DiffPage", handlers: { diff: { postMessage: (message) => posts.push(message) } }, isReady: () => sent("ready").length === 1 }));
after(unload);

test("a patch splits into the blocks the backend discards", () => {
  const name = (line) => (line.t === "-" ? `-${line.oldNo}` : `+${line.newNo}`);
  const blocks = parseDiff(patch).flatMap((file, index) =>
    blocksOf(file).map(({ hunk, block, first, last }) => ({ selection: [index, hunk, block], first: name(first), last: name(last) })));
  assert.deepEqual(blocks, expected.map(({ selection, first, last }) => ({ selection, first, last })));
});

const hunk = (path, header, lines) => `diff --git a/${path} b/${path}\nindex 1111111..2222222 100644\n--- a/${path}\n+++ b/${path}\n${header}\n${lines.join("\n")}\n`;
/** Changes the library draws in another order than git's: one line above a changed one, lines
 *  round a changed one, and a blank line beside others. */
const reordered = [
  hunk("above.js", "@@ -1,3 +1,4 @@", [" const a = 1;", "-const total = sum(items);", "+log('start');", "+const total = sum(items, 0);", " done();"]),
  hunk("round.js", "@@ -1,5 +1,3 @@", [" const a = 1;", "-removeMe();", "-const total = sum(items);", "-cleanup();", "+const total = sum(items, 0);", " done();"]),
  hunk("blank.js", "@@ -1,7 +1,7 @@", [" one", "-two", "+TWO", " three", " ", " ", " ", "+", " four"]).replace("@@ -1,7 +1,7 @@", "@@ -1,7 +1,8 @@"),
];
/** The rows the library draws, in its order. */
const rows = (diff) =>
  diff.hunks.flatMap((each) => {
    const from = (index) => index - each.deletionLineIndex + each.deletionStart, to = (index) => index - each.additionLineIndex + each.additionStart;
    const run = (count, name) => Array.from({ length: count }, (_, i) => name(i));
    return each.hunkContent.flatMap((content) => content.type === "context"
      ? run(content.lines, (i) => ` ${to(content.additionLineIndex) + i}`)
      : [...run(content.deletions, (i) => `-${from(content.deletionLineIndex) + i}`), ...run(content.additions, (i) => `+${to(content.additionLineIndex) + i}`)]);
  });

test("rows are drawn in git's order, which a block is discarded by", () => {
  const library = (each) => parsePatchFiles(each)[0].files[0];
  const git = (file) => file.hunks.flatMap(({ lines }) => lines.map((line) => (line.t === "-" ? `-${line.oldNo}` : `${line.t}${line.newNo}`)));
  for (const each of reordered) {
    const [file] = parseDiff(each);
    assert.notDeepEqual(rows(library(each)), git(file), `${file.newPath}: the library no longer moves this one`);
    assert.deepEqual(rows(inGitOrder(library(each), file)), git(file), file.newPath);
  }
  const files = parseDiff(patch);
  splitPatch(patch).forEach((each, index) => {
    if (files[index].hunks.length) assert.deepEqual(rows(inGitOrder(library(each), files[index])), git(files[index]), files[index].newPath);
  });
  // A patch that lost the blank lines at its end is still drawn.
  const cut = hunk("cut.txt", "@@ -1,3 +1,3 @@", ["-one", "+ONE", " two", " "]).trimEnd();
  assert.deepEqual(rows(inGitOrder(library(cut), parseDiff(cut)[0])), ["-1", "+1", " 2"]);
  // A file the library read otherwise is not drawn, rather than drawn with buttons for other lines.
  assert.equal(inGitOrder(library(reordered[0]), parseDiff(reordered[1])[0]), null);
});

test("a patch is split where its files begin, and only there", () => {
  const tricky = hunk("a.txt", "@@ -1 +1 @@", ["-x", "+one\rdiff --git a/q b/q\u2028diff --git a/r b/r"]) + hunk("b.txt", "@@ -1 +1 @@", ["-y", "+z"]);
  assert.equal(parseDiff(tricky).length, 2);
  assert.deepEqual(splitPatch(tricky).map((each) => parseDiff(each)[0].newPath), ["a.txt", "b.txt"]);
  assert.deepEqual(splitPatch(""), []);
  assert.equal(splitPatch(`warning: something\n${tricky}`).length, 2);
});

test("the page draws every file and tells the app which", async () => {
  window.nativeDiff.render(snapshot());
  await waitFor(() => drawn().length === FILES.length, "the files");
  assert.deepEqual(drawn(), FILES);
  assert.deepEqual(sent("files").at(-1).files.map((file) => file.path), FILES);
  assert.deepEqual(sent("files").at(-1).files.map((file) => file.status),
    ["modified", "modified", "deleted", "renamed", "added", "modified", "modified", "modified"]);
  assert.deepEqual(sent("files").at(-1).untracked, ["Notes.md"]);
  assert.ok(text().includes("Binary file"));
  assert.ok(text().includes("Untracked files"));
});

test("each block's button discards that block, at the revision shown", async () => {
  await waitFor(() => discards().length === expected.length, "a button for each block");
  for (const button of discards()) button.click();
  assert.deepEqual(sent("discard"), expected.map(({ selection }) => ({ type: "discard", selection, revision: "r1" })));
});

test("a file opens from its header and an untracked one from its name; a deleted one does not", () => {
  document.querySelector('[data-diff-file-path="fä.txt"] .cascade-diff-open').click();
  document.querySelector("[data-untracked-path] button").click();
  assert.deepEqual(sent("open"), [{ type: "open", path: "fä.txt", line: 1 }, { type: "open", path: "Notes.md", line: 1 }]);
  assert.equal(document.querySelector('[data-diff-file-path="gone.py"] .cascade-diff-open'), null);
});

test("a refresh keeps a collapsed file collapsed, and revealing it opens it", async () => {
  const collapsed = () => [...document.querySelectorAll('[data-collapsed="true"]')].map((element) => element.dataset.diffFilePath);
  document.querySelector('[data-diff-file-path="fä.txt"] .cascade-diff-chevron').click();
  await waitFor(() => collapsed().length === 1, "the file to collapse");
  window.nativeDiff.render(snapshot({ revision: "r2", untracked: [] }));
  await waitFor(() => !text().includes("Untracked files"), "the refresh");
  assert.deepEqual(collapsed(), ["fä.txt"]);
  posts.length = 0;
  discards()[0].click();
  assert.equal(sent("discard")[0].revision, "r2");
  window.nativeDiff.reveal("file", 1);
  await waitFor(() => collapsed().length === 0, "the revealed file to open");
});

test("a button that has the keyboard does not become another block's", async () => {
  const lines = Array.from({ length: 9 }, (_, i) => ` line ${i}`);
  window.nativeDiff.render(snapshot({ diff: hunk("a.txt", "@@ -1,10 +1,10 @@", [...lines, "-old", "+new"]), revision: "k1", untracked: [] }));
  await waitFor(() => drawn().join() === "a.txt" && discards().length === 1, "one block");
  discards()[0].focus();
  assert.equal(document.activeElement, discards()[0]);
  window.nativeDiff.render(snapshot({ diff: hunk("a.txt", "@@ -1,10 +1,11 @@", ["+first", ...lines, "-old", "+new"]), revision: "k2", untracked: [] }));
  await waitFor(() => discards().length === 2, "the block before it");
  assert.ok(!discards().includes(document.activeElement));
});

test("a file listed twice, its type changed, is never left behind on another's place", async () => {
  const twice = [
    "diff --git a/link b/link\ndeleted file mode 100644\nindex 1111111..0000000\n--- a/link\n+++ /dev/null\n@@ -1 +0,0 @@\n-text\n",
    "diff --git a/link b/link\nnew file mode 120000\nindex 0000000..2222222\n--- /dev/null\n+++ b/link\n@@ -0,0 +1 @@\n+target\n\\ No newline at end of file\n",
  ].join("");
  window.nativeDiff.render(snapshot({ diff: twice, revision: "r3", untracked: [] }));
  await waitFor(() => drawn().join() === "link,link", "both entries");
  window.nativeDiff.render(snapshot({ diff: hunk("a.txt", "@@ -1 +1 @@", ["-x", "+y"]) + twice, revision: "r4", untracked: [] }));
  await waitFor(() => drawn().join() === "a.txt,link,link", "the file before them, and nothing more");
  await waitFor(() => discards().length === 3, "a button for each");
  posts.length = 0;
  for (const button of discards()) button.click();
  assert.deepEqual(sent("discard").map((message) => message.selection), [[0, 0, 0], [1, 0, 0], [2, 0, 0]]);
});

test("a commit's patch starts afresh, with nothing to discard; words from the app stay text", async () => {
  document.querySelector(".cascade-diff-chevron").click();
  await waitFor(() => document.querySelector('[data-collapsed="true"]'), "a collapsed file");
  window.nativeDiff.render(snapshot({ revision: null, untracked: [], labels: { ...labels, openFile: "Ouvrir <b>le fichier</b>" } }));
  await waitFor(() => discards().length === 0, "the commit's patch");
  assert.equal(document.querySelector('[data-collapsed="true"]'), null);
  assert.equal(document.querySelector(".cascade-diff-open").textContent, "Ouvrir <b>le fichier</b>");
  window.nativeDiff.render(snapshot({ diff: "", revision: null, untracked: [] }));
  await waitFor(() => text().includes("No changes (empty or merge commit)."), "the empty commit");
  window.nativeDiff.render(snapshot({ diff: "", untracked: [] }));
  await waitFor(() => text().includes("No uncommitted changes"), "no changes");
});

test("the app's theme and code font reach the diff", async () => {
  const root = document.documentElement;
  window.nativeDiff.setTheme("dark");
  await waitFor(() => root.classList.contains("dark"), "dark");
  window.nativeDiff.setFont({ family: "Fira Code", size: 15 });
  assert.equal(root.style.getPropertyValue("--app-font-size-chat-code"), "15px");
  assert.ok(root.style.getPropertyValue("--font-chat-code-family").startsWith('"Fira Code"'));
  window.nativeDiff.setFont({ family: 'x"; } body { display: none', size: 15 });
  assert.ok(root.style.getPropertyValue("--font-chat-code-family").startsWith('"Fira Code"'));
});
