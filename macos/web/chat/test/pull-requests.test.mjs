// The Pull Requests page (PullRequestsPage.html): Synara's code review page behind the bridge.
// Pushes what the app pushes and checks what the page lists, asks of the app, and hands to it.
import assert from "node:assert/strict";
import { after, before, test } from "node:test";

import { loadPage, text, unload, waitFor } from "./harness.mjs";

const PROJECT = { id: "p1", name: "Widgets", cwd: "/Users/me/widgets" };
const REPO = "owner/widgets";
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
const detail = () => ({
  ...shared, workspaceRoot: PROJECT.cwd, body: "The hinge **squeaks**.", mergeable: "MERGEABLE", mergeStateStatus: "CLEAN",
  changedFiles: 1, mergedAt: null, closedAt: null, maintainerCanModify: true, reviewers: [],
  checks: [{ name: "build", status: "failure", description: null, url: null, startedAt: null, completedAt: null }],
  comments: [{ id: "c", kind: "issue-comment", author: actor("bob"), body: "Needs oil", createdAt: "2026-12-01T11:00:00Z", updatedAt: null, url: null, path: null, reviewState: null }],
  commentsTruncated: false, commentsIncomplete: false,
  commits: [{ oid: "abc1234", messageHeadline: "Oil it", messageBody: "", committedDate: "2026-12-01T09:00:00Z", authors: [actor("ann")] }],
  mergeCapabilities: { merge: true, squash: true, rebase: false, deleteBranchOnMerge: false }, stack: null, stackMetadataIncomplete: false,
});

let page;
before(async () => {
  // A choice an earlier page saved, which the chips do not offer.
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
  page.push("context", { appearance: "dark", locale: "en-US", active: true, projects: [PROJECT] });
  await waitFor(() => text().includes("Mend the hinge") && text().includes("Paint the door"), "both pull requests");
  await waitFor(() => JSON.parse(localStorage.getItem("synara:app-settings:v1")).githubInboxInvolvement === "everything", "a choice the chips offer");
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

test("chips pick how a pull request involves the person, and count each", async () => {
  const kept = items;
  items = [...items.slice(0, 2), item(10, "Fit the lock", { assignees: [actor("me")], viewerInvolvement: { authored: false, assigned: true, involved: true } })];
  page.push("pullRequests", { kind: "look" });
  const chips = () => [...document.querySelectorAll('[role=radiogroup][aria-label="Involvement"] [role=radio]')];
  const chip = (label) => chips().find((element) => element.textContent.startsWith(label));
  const picked = () => chips().filter((element) => element.getAttribute("aria-checked") === "true").map((element) => element.textContent);
  // An Overview total picked "Created" above, in the one project.
  await waitFor(() => chips().map((element) => element.textContent).join() === "All3,Created1,Assigned2", "the counts");
  assert.deepEqual(picked(), ["Created1"]);
  const before = reads().length;
  chip("Assigned").click();
  await waitFor(() => text().includes("Fit the lock") && text().includes("Paint the door") && !text().includes("Mend the hinge"), "what is assigned");
  chip("All").click();
  await waitFor(() => ["Fit the lock", "Mend the hinge", "Paint the door"].every((title) => text().includes(title)), "all of them");
  assert.deepEqual(picked(), ["All3"]);
  assert.equal(reads().length, before, "a chip reads nothing again");
  assert.equal(document.querySelector('[role=radiogroup][aria-label="Kind"]'), null);
  items = kept;
  page.push("pullRequests", { kind: "look" });
  await waitFor(() => text().includes("Hang the bell"), "the list back");
});

test("an empty list speaks of pull requests alone", async () => {
  const kept = items;
  items = [];
  page.push("pullRequests", { kind: "look" });
  await waitFor(() => text().includes("No pull requests found"), "the empty list");
  items = kept;
  page.push("pullRequests", { kind: "look" });
  await waitFor(() => text().includes("Mend the hinge"), "the list back");
});

test("a pull request opens with its description, checks and comments", async () => {
  [...document.querySelectorAll("button, [role=button], a")].find((element) => element.textContent.includes("Mend the hinge")).click();
  const read = await waitFor(() => page.requests.find((request) => request.method === "pullRequests.detail"), "a detail request");
  assert.deepEqual(read.params, { projectId: PROJECT.id, repository: REPO, number: 7 });
  await waitFor(() => text().includes("squeaks") && text().includes("Needs oil"), "the description and the comment");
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
