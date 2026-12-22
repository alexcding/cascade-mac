// Whether an open pull request's tabs are GitHub's own pages, and which pull request is open.
import type { GitHubInboxItem, ProjectId, PullRequestDetail, PullRequestDetailInput } from "@synara/contracts";
import { useQueryClient } from "@tanstack/react-query";
import { createContext, useContext, useSyncExternalStore } from "react";

import { githubInboxQueryKeys } from "~/lib/githubInboxQueryOptions";
import { pullRequestQueryKeys } from "~/lib/pullRequestReactQuery";

import { latestPush, onPush, type PullRequestsContext } from "../bridge";

const subscribe = (listener: () => void) => onPush("context", listener);
const read = () => latestPush<PullRequestsContext>("context")?.gitHubPages === true;

/** GitHub's pages need the app's web pages signed in to GitHub. Without, the tabs are Synara's own,
 *  read through `gh`. */
export function useGitHubPages(): boolean {
  return useSyncExternalStore(subscribe, read, read);
}

export const OpenPullRequest = createContext<{ projectId: ProjectId; repository: string; number: number } | null>(null);

/** What the list knows of the open pull request: its title and address, before its detail is read. */
export function useListedPullRequest(): Extract<GitHubInboxItem, { kind: "pullRequest" }> | null {
  const open = useContext(OpenPullRequest);
  const queryClient = useQueryClient();
  if (!open) return null;
  for (const [, list] of queryClient.getQueriesData<{ items?: ReadonlyArray<GitHubInboxItem> }>({ queryKey: githubInboxQueryKeys.all })) {
    for (const item of list?.items ?? []) {
      if (item.kind === "pullRequest" && item.number === open.number && item.repository.toLowerCase() === open.repository.toLowerCase()) {
        return { ...item, projectId: open.projectId };
      }
    }
  }
  return null;
}

/** The open pull request's address, from its detail once read, or from the list. */
export function useOpenPullRequestPage(): (PullRequestDetailInput & { url: string }) | null {
  const open = useContext(OpenPullRequest);
  const listed = useListedPullRequest();
  const queryClient = useQueryClient();
  const detail = open && queryClient.getQueryData<PullRequestDetail>(pullRequestQueryKeys.detail(open));
  return detail ?? listed;
}
