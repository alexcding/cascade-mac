// The Pull Requests page (PullRequestsPage.html): Synara's code review page behind the bridge.
// Pushes what the app pushes and checks what the page lists, asks of the app, and hands to it.
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { after, before, test } from "node:test";

import { loadPage, text, unload, waitFor } from "./harness.mjs";

const PROJECT = { id: "p1", name: "Widgets", cwd: "/Users/me/widgets" };
const REPO = "owner/widgets";
const CONTEXT = { appearance: "dark", locale: "en-US", active: true, projects: [PROJECT] };
const actor = (login) => ({ login, name: null, avatarUrl: null, url: null });
const item = (number, title, more = {}) => ({
  kind: "pullRequest", projectId: PROJECT.id, projectTitle: PROJECT.name, repository: REPO, number, title,
  url: `https://github.com/${REPO}/pull/${number}`, author: actor("ann"), headBranch: "fix", baseBranch: "main",
  state: "open", isDraft: false, additions: 3, deletions: 1, createdAt: "2026-12-01T10:00:00Z",
  updatedAt: "2026-12-02T10:00:00Z", reviewDecision: null, viewerReviewRequested: false, isPinned: false,
  projectContexts: [{ projectId: PROJECT.id, projectTitle: PROJECT.name, isPinned: false }], mergeability: "mergeable",
  stack: null, labels: [], commentCount: 0, assignees: [],
  viewerInvolvement: { authored: false, assigned: false, involved: false }, ...more,
});
let items = [
  item(7, "Mend the hinge", { author: actor("me"), viewerInvolvement: { authored: true, assigned: false, involved: true } }),
  item(8, "Paint the door", { viewerReviewRequested: true, viewerInvolvement: { authored: false, assigned: true, involved: true } }),
];
const list = () => ({
  viewer: "me", items, errors: [], rateLimit: null, reviewRequestedCount: 1, reviewRequestedCountIncomplete: false,
  repositoryBatches: [{ repository: REPO, projectIds: [PROJECT.id], truncatedPullRequests: false, truncatedIssues: false, fetchedAt: "2026-12-02T10:00:00Z" }],
});
const { kind: _kind, isPinned: _pinned, projectContexts: _contexts, viewerReviewRequested: _asked, commentCount: _count, assignees: _assignees, viewerInvolvement: _involvement, ...shared } = items[0];
const detail = ({ number } = {}) => ({
  ...shared, ...(number === 8 ? { number, title: "Paint the door", author: actor("ann"), url: `https://github.com/${REPO}/pull/8` } : {}), workspaceRoot: PROJECT.cwd, body: 'The hinge **squeaks**.', mergeable: "MERGEABLE", mergeStateStatus: "CLEAN",
  changedFiles: 1, mergedAt: null, closedAt: null, maintainerCanModify: true, reviewers: [],
  checks: [{ name: "build", status: "failure", description: null, url: null, startedAt: null, completedAt: null }],
  comments: [{ id: "c", kind: "issue-comment", author: actor("bob"), body: "Needs oil", createdAt: "2026-12-01T11:00:00Z", updatedAt: null, url: null, path: null, reviewState: null }],
  commentsTruncated: false, commentsIncomplete: false,
  commits: [{ oid: "abc1234", messageHeadline: "Oil it", messageBody: "", committedDate: "2026-12-01T09:00:00Z", authors: [actor("ann")] }],
  mergeCapabilities: { merge: true, squash: true, rebase: false, deleteBranchOnMerge: false }, stack: null, stackMetadataIncomplete: false,
});

let page;
before(async () => {
  // A choice an earlier page saved, which the app's tabs do not offer.
  page = await loadPage({ entry: "PullRequestsPage", storage: { "synara:app-settings:v1": JSON.stringify({ githubInboxInvolvement: "involved" }) } });
  page.answerWith("githubInbox.list", list);
  page.answerWith("pullRequests.detail", detail);
});
after(unload);

const events = (name) => page.posted.filter((message) => message.kind === "event" && message.name === name);
const reads = () => page.requests.filter((request) => request.method === "githubInbox.list");
const button = (label) => [...document.querySelectorAll("button")].find((element) => element.textContent.trim() === label || element.getAttribute("aria-label") === label);

test("the page lists the projects' pull requests, under its own name", async () => {
  assert.equal(events("ready").length, 1);
  page.push("context", CONTEXT);
  await waitFor(() => text().includes("Mend the hinge") && text().includes("Paint the door"), "both pull requests");
  await waitFor(() => JSON.parse(localStorage.getItem("synara:app-settings:v1")).githubInboxInvolvement === "everything", "a choice the tabs offer");
  // Said again when the settings change: the same word twice is one.
  await waitFor(() => events("involvement").length > 0, "the tabs told which it is");
  assert.deepEqual([...new Set(events("involvement").map((event) => event.payload.involvement))], ["everything"]);
  assert.ok(text().includes("Pull Requests"));
  assert.ok(!text().includes("Code review"));
  assert.equal(reads()[0].params.look, true);
  assert.equal(document.documentElement.classList.contains("dark"), true);
});

test("a read the backend's sync asks for is no look; one for a person is", async () => {
  const before = reads().length;
  items = [...items, item(9, "Hang the bell")];
  page.push("pullRequests", { kind: "synced" });
  await waitFor(() => text().includes("Hang the bell"), "the synced list");
  assert.deepEqual(reads().slice(before).map((read) => read.params.look), [false]);
  page.push("pullRequests", { kind: "look" });
  await waitFor(() => reads().length === before + 2, "the look's read");
  assert.equal(reads().at(-1).params.look, true);
});

test("an Overview total shows its pull requests alone", async () => {
  page.push("pullRequests", { kind: "show", involvement: "assigned" });
  await waitFor(() => !text().includes("Mend the hinge") && text().includes("Paint the door"), "the review queue");
  page.push("pullRequests", { kind: "show", involvement: "authored", projectId: PROJECT.id });
  await waitFor(() => text().includes("Mend the hinge") && !text().includes("Paint the door"), "the person's own");
});

test("the app's tabs pick how a pull request involves the person, and are told how many each lists", async () => {
  const kept = items;
  items = [...items.slice(0, 2), item(10, "Fit the lock", { assignees: [actor("me")], viewerInvolvement: { authored: false, assigned: true, involved: true } })];
  page.push("pullRequests", { kind: "look" });
  const chosen = () => events("involvement").at(-1).payload.involvement;
  // An Overview total picked "Created" above, in the one project.
  await waitFor(() => JSON.stringify(events("involvementCounts").at(-1)?.payload) === '{"everything":3,"authored":1,"assigned":2}', "the counts");
  assert.equal(chosen(), "authored");
  const before = reads().length;
  page.push("pullRequests", { kind: "involve", involvement: "assigned" });
  await waitFor(() => text().includes("Fit the lock") && text().includes("Paint the door") && !text().includes("Mend the hinge"), "what is assigned");
  assert.equal(chosen(), "assigned");
  page.push("pullRequests", { kind: "involve", involvement: "everything" });
  await waitFor(() => ["Fit the lock", "Mend the hinge", "Paint the door"].every((title) => text().includes(title)), "all of them");
  assert.equal(chosen(), "everything");
  assert.equal(reads().length, before, "a tab reads nothing again");
  assert.equal(document.querySelector("[role=radiogroup]"), null, "the page draws no tabs of its own over the list");
  items = kept;
  page.push("pullRequests", { kind: "look" });
  await waitFor(() => text().includes("Hang the bell"), "the list back");
});

test("the counts go while the list the filters ask for is not there", async () => {
  const counts = () => JSON.stringify(events("involvementCounts").at(-1).payload);
  const press = (element) => {
    for (const type of ["pointerdown", "mousedown", "pointerup", "mouseup", "click"]) {
      element.dispatchEvent(new window.MouseEvent(type, { bubbles: true, cancelable: true, button: 0, detail: 1 }));
    }
  };
  const state = async (name) => {
    press(document.querySelector('button[title="Filter"]'));
    press(await waitFor(() => [...document.querySelectorAll("[role=menuitemradio]")].find((element) => element.textContent.trim() === name), name));
  };
  assert.notEqual(counts(), "{}");
  let answer;
  page.answerWith("githubInbox.list", (params) => (params.state === "open" ? list() : new Promise((resolve) => (answer = () => resolve({ ...list(), items: [] })))));
  await state("Closed");
  await waitFor(() => answer && counts() === "{}", "no counts for a list not read yet");
  answer();
  await waitFor(() => counts() === '{"everything":0,"authored":0,"assigned":0}', "the closed list's");
  document.activeElement.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
  await waitFor(() => !document.querySelector('[data-slot="menu-popup"]'), "the menu closed");
  page.answerWith("githubInbox.list", list);
  page.push("pullRequests", { kind: "show", involvement: "authored" });
  page.push("pullRequests", { kind: "involve", involvement: "everything" });
  await waitFor(() => text().includes("Mend the hinge") && text().includes("Paint the door"), "the open list back");
});

test("an empty list speaks of pull requests alone", async () => {
  const kept = items;
  items = [];
  page.push("pullRequests", { kind: "look" });
  await waitFor(() => text().includes("No pull requests found"), "the empty list");
  // A tab is no filter: with none set an empty one offers none to clear.
  page.push("pullRequests", { kind: "involve", involvement: "assigned" });
  await waitFor(() => events("involvement").at(-1).payload.involvement === "assigned", "the Assigned tab");
  assert.equal(button("Clear filters"), undefined);
  assert.ok(text().includes("Nothing here"), text());
  // With one set, clearing it stays on the tab.
  page.push("pullRequests", { kind: "show", involvement: "assigned", projectId: PROJECT.id });
  (await waitFor(() => [...document.querySelectorAll("button")].find((element) => element.textContent.trim() === "Clear filters"), "Clear filters")).click();
  await waitFor(() => !button("Clear filters"), "the project cleared");
  assert.equal(events("involvement").at(-1).payload.involvement, "assigned");
  page.push("pullRequests", { kind: "involve", involvement: "everything" });
  items = kept;
  page.push("pullRequests", { kind: "look" });
  await waitFor(() => text().includes("Mend the hinge"), "the list back");
});

const gaps = () => events("gap").map((event) => event.payload);
const tabs = () => [...document.querySelectorAll("[role=radio]")];
const tab = (name) => tabs().find((element) => element.textContent.trim().startsWith(name));

test("a pull request opens on the app's Summary, under its title", async () => {
  assert.equal(events("list").at(-1).payload.width, document.querySelector(".\\@container\\/list").closest("section").getBoundingClientRect().width);
  let answer;
  page.answerWith("pullRequests.detail", (params) => new Promise((resolve) => (answer = () => resolve(detail(params)))));
  [...document.querySelectorAll("button, [role=button], a")].find((element) => element.textContent.includes("Mend the hinge")).click();
  // The app's is up, under the title the list knows, before the detail is read for the buttons.
  await waitFor(() => answer && gaps().at(-1)?.url === `https://github.com/${REPO}/pull/7`, "the gap at once");
  assert.ok([...document.querySelectorAll("h1")].some((title) => title.textContent === "Mend the hinge"));
  assert.equal(button("Send to agent"), undefined);
  const told = gaps().length;
  answer();
  page.answerWith("pullRequests.detail", detail);
  await waitFor(() => button("Send to agent"), "the buttons");
  assert.ok(gaps().slice(told).every((place) => place.url), "it stays up as they come");
  const read = await waitFor(() => page.requests.find((request) => request.method === "pullRequests.detail"), "a detail request");
  assert.deepEqual(read.params, { projectId: PROJECT.id, repository: REPO, number: 7 });
  await waitFor(() => document.querySelector("[data-pull-request-gap=summary]") && gaps().length > 0, "the gap");
  assert.equal(gaps().at(-1).tab, "summary");
  assert.equal(gaps().at(-1).url, `https://github.com/${REPO}/pull/7`);
  assert.ok([...document.querySelectorAll("h1")].some((title) => title.textContent === "Mend the hinge"));
  // What the app's says is not said twice, and it has the timeline.
  assert.ok(!text().includes("squeaks") && !text().includes("Needs oil"));
  assert.deepEqual(tabs().map((element) => element.textContent.trim().replace(/[^a-z].*$/i, "")), ["Summary", "Changes"]);
});

test("Send to agent goes to the app, which owns sessions", async () => {
  (await waitFor(() => button("Send to agent"), "Send to agent")).click();
  await waitFor(() => events("startSession").length === 1, "a startSession event");
  const { payload } = events("startSession")[0];
  assert.equal(payload.action, "send");
  assert.equal(payload.projectId, PROJECT.id);
  assert.equal(payload.url, `https://github.com/${REPO}/pull/7`);
  assert.equal("prompt" in payload, false);
  assert.equal(events("error").length, 0, JSON.stringify(events("error")));
});

test("each tab is a gap the app fills, which it is told the place of", async () => {
  // The first time, its code is still to be fetched: the changes are up all the while.
  const first = gaps().length;
  tab("Changes").click();
  await waitFor(() => document.querySelector("[data-pull-request-gap=changes]") && gaps().at(-1).tab === "changes", "the other gap");
  await new Promise((resolve) => setTimeout(resolve, 100));
  assert.ok(gaps().slice(first).every((place) => place.url), "one takes the other's place");
  assert.equal(gaps().at(-1).url, `https://github.com/${REPO}/pull/7`);
  assert.equal(gaps().at(-1).covered, false);
  // Which pull request's changes the app reads.
  const { projectId, repository, number } = gaps().at(-1);
  assert.deepEqual({ projectId, repository, number }, { projectId: PROJECT.id, repository: REPO, number: 7 });
  assert.equal(page.requests.some((request) => request.method === "pullRequests.diff"), false, "the app reads the diff");
  // A menu of the page opens over the app's, and takes the clicks until it closes.
  const menu = document.createElement("div");
  menu.dataset.slot = "menu-popup";
  document.body.append(menu);
  await waitFor(() => gaps().at(-1).covered === true, "covered by a menu");
  menu.remove();
  await waitFor(() => gaps().at(-1).covered === false, "the menu closed");
  // A link in one tab leads to the other; what was done there shows in the title and the buttons.
  const details = () => page.requests.filter((request) => request.method === "pullRequests.detail").length;
  // Once both are loaded one takes the other's place.
  const before = details(), told = gaps().length, reads = page.requests.filter((request) => request.method === "githubInbox.list").length;
  page.push("pullRequests", { kind: "tab", tab: "summary" });
  await waitFor(() => gaps().at(-1).tab === "summary", "Summary");
  await waitFor(() => details() > before, "the detail read again");
  page.push("pullRequests", { kind: "tab", tab: "changes" });
  await waitFor(() => gaps().at(-1).tab === "changes", "Changes");
  assert.ok(gaps().slice(told).every((place) => place.url), "nothing between them");
  assert.equal(page.requests.filter((request) => request.method === "githubInbox.list").length, reads, "a tab reads no list");
  assert.equal(events("error").length, 0, JSON.stringify(events("error")));
});

test("what is done in the app's view shows in the page, and a stack's other pull request opens in it", async () => {
  const details = () => page.requests.filter((request) => request.method === "pullRequests.detail").map((request) => request.params.number);
  const before = details().length;
  page.push("pullRequests", { kind: "changed", projectId: PROJECT.id, repository: REPO, number: 7 });
  await waitFor(() => details().length > before, "the detail read again");
  page.push("pullRequests", { kind: "open", projectId: PROJECT.id, repository: REPO, number: 8 });
  await waitFor(() => gaps().at(-1).url === `https://github.com/${REPO}/pull/8`, "the other's gap");
  assert.equal(details().at(-1), 8);
  await waitFor(() => [...document.querySelectorAll("h1")].some((title) => title.textContent === "Paint the door"), "its title");
  assert.ok(!page.requests.some((request) => ["pullRequests.diff", "pullRequests.comment"].includes(request.method)), "the app reads and writes the rest");
  assert.equal(events("error").length, 0, JSON.stringify(events("error")));
});

test("the page carries none of what the app draws in its place", () => {
  const out = new URL("../../../Resources/ChatPage/", import.meta.url);
  const files = readdirSync(out).filter((name) => name.endsWith(".js"));
  // Synara's Markdown brings a highlighter's every language, diagrams and maths: hundreds of files, for nothing shown here.
  assert.ok(files.length < 20, `${files.length} scripts`);
  for (const name of files) assert.doesNotMatch(readFileSync(new URL(name, out), "utf8"), /katex|mermaidAPI|createHighlighter/i, name);
});
