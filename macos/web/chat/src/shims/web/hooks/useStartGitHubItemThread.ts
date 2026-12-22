// Shim of apps/web/src/hooks/useStartGitHubItemThread.ts.
//
// Synara checks the pull request out and opens a new chat with a card about it in the composer.
// In Cascade an agent works in a session, which has a worktree of its own, so the app is told
// what was asked and does what a click on a pull request does everywhere else: it goes to the
// session the pull request already has, or opens New Task on it. "Fix findings" and "Resolve
// conflicts" carry Synara's own prompt for the agent.
import type { ProjectId } from "@synara/contracts";

import type { PullRequestContextDraft } from "~/lib/pullRequestContext";

import { emit } from "../../../bridge";

export type GitHubItemThreadAction = "send" | "findings" | "conflicts";

export interface StartGitHubItemThreadRequest {
  action: GitHubItemThreadAction;
  projectId: ProjectId;
  pullRequestUrl?: string;
  card: (environment: { checkedOut: boolean }) => PullRequestContextDraft;
  errorTitle: string;
}

function start(request: StartGitHubItemThreadRequest): void {
  if (!request.pullRequestUrl) return;
  const card = request.card({ checkedOut: true });
  emit("startSession", {
    action: request.action,
    projectId: request.projectId,
    url: request.pullRequestUrl,
    title: card.title,
    ...(request.action === "send" ? {} : { prompt: card.text }),
  });
}

export function useStartGitHubItemThread(_input: { workspaceRoot: string | null }): {
  start: (request: StartGitHubItemThreadRequest) => void;
  pendingAction: GitHubItemThreadAction | null;
} {
  return { start, pendingAction: null };
}
